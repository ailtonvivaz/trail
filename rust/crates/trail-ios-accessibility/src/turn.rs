//! Whose turn it is.
//!
//! The process has one `AXPTranslator`, and its code is not made for two threads at once. Nearly
//! all of a read is the wait for the Simulator to answer, outside that code, so a read lends its
//! turn while it waits and the reads of other Simulators go on.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::marker::PhantomData;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_base::OnDrop;

/// How often a thread in line looks whether its caller gave up. One that stays until its turn comes
/// only wakes up for it.
const CANCEL_CHECK_INTERVAL: Duration = Duration::from_millis(20);

#[derive(Default)]
struct State {
    last_ticket: u64,
    /// The ticket whose turn it is. Nobody waits while it is nobody's.
    turn: Option<u64>,
    waiting: VecDeque<(u64, Arc<Condvar>)>,
}

/// A line for what one thread uses at a time: first come, first served.
#[derive(Default)]
pub(crate) struct Line(Mutex<State>);

impl Line {
    /// Waits for the turn, however long the line is.
    pub fn take(self: &Arc<Self>) -> Turn {
        self.wait(None);
        Turn::of(self)
    }

    /// Waits for the turn; `None` when `cancelled` is set first.
    pub fn take_unless(self: &Arc<Self>, cancelled: &AtomicBool) -> Option<Turn> {
        self.wait(Some(cancelled)).then(|| Turn::of(self))
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether the turn came; `false` only when `cancelled` is set while still in line.
    fn wait(&self, cancelled: Option<&AtomicBool>) -> bool {
        let mut state = self.state();
        state.last_ticket += 1;
        let ticket = state.last_ticket;
        if state.turn.is_none() {
            state.turn = Some(ticket);
            return true;
        }
        let called = Arc::new(Condvar::new());
        state.waiting.push_back((ticket, called.clone()));
        while state.turn != Some(ticket) {
            if cancelled.is_some_and(|cancelled| cancelled.load(Ordering::Relaxed)) {
                state.waiting.retain(|(waiting, _)| *waiting != ticket);
                return false;
            }
            state = match cancelled {
                Some(_) => called.wait_timeout(state, CANCEL_CHECK_INTERVAL).unwrap_or_else(PoisonError::into_inner).0,
                None => called.wait(state).unwrap_or_else(PoisonError::into_inner),
            };
        }
        true
    }

    /// Hands the turn straight to the next in line, so a thread that comes later never goes first.
    fn give_back(&self) {
        let mut state = self.state();
        state.turn = None;
        if let Some((ticket, called)) = state.waiting.pop_front() {
            state.turn = Some(ticket);
            called.notify_one();
        }
    }
}

/// This thread's turn, given back when dropped.
pub(crate) struct Turn {
    line: Arc<Line>,
    lends: bool,
    /// What [`lend`] gives away is the turn of the calling thread.
    _thread: PhantomData<*const ()>,
}

impl Turn {
    fn of(line: &Arc<Line>) -> Self {
        Self { line: line.clone(), lends: false, _thread: PhantomData }
    }

    /// From now on [`lend`] gives this turn away while the thread waits. `put_back` runs each time
    /// it comes back, before anything else uses what the turn is for.
    pub fn lend_while_waiting(&mut self, put_back: impl Fn() + 'static) {
        self.lends = true;
        LENT.set(Some(Lent { line: self.line.clone(), put_back: Rc::new(put_back) }));
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        if self.lends {
            // What `put_back` keeps is let go while the turn is still this thread's.
            drop(LENT.take());
        }
        self.line.give_back();
    }
}

#[derive(Clone)]
struct Lent {
    line: Arc<Line>,
    put_back: Rc<dyn Fn()>,
}

thread_local! {
    /// The turn this thread lends while it waits.
    static LENT: RefCell<Option<Lent>> = const { RefCell::new(None) };
}

/// Runs `wait` with this thread's turn lent to the next in line; a thread with none to lend just
/// waits. `wait` must not use what the turn is for.
///
/// The turn is always taken back, whatever `wait` answers: the thread still has the translator's
/// code to return through. Nobody keeps a turn while waiting for a Simulator, so that takes as long
/// as the others' work on the Mac, and a caller that gave up is not held by it.
pub(crate) fn lend<T>(wait: impl FnOnce() -> T) -> T {
    let Some(lent) = LENT.with_borrow(Clone::clone) else { return wait() };
    lent.line.give_back();
    let _taken_back = OnDrop::new(|| {
        lent.line.wait(None);
        (lent.put_back)();
    });
    wait()
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::sync::mpsc;
    use std::thread;

    use super::*;

    /// Returns once `count` threads are in line.
    fn until_waiting(line: &Line, count: usize) {
        while line.state().waiting.len() != count {
            thread::yield_now();
        }
    }

    #[test]
    fn a_lent_turn_serves_the_next_in_line_and_comes_back_before_the_thread_goes_on() {
        let line: Arc<Line> = Arc::default();
        let (events, log) = mpsc::channel();
        let (answer, answered) = mpsc::channel::<u8>();
        let (waiting, lent) = mpsc::channel();
        let reader = thread::spawn({
            let (line, events) = (line.clone(), events.clone());
            move || {
                let mut turn = line.take();
                let put_back = events.clone();
                turn.lend_while_waiting(move || put_back.send("put back").unwrap());
                let answer = lend(|| {
                    waiting.send(()).unwrap();
                    answered.recv().unwrap()
                });
                events.send("went on").unwrap();
                answer
            }
        });
        lent.recv().unwrap();
        let turn = line.take();
        // The answer arrives while the turn is somebody else's.
        answer.send(7).unwrap();
        until_waiting(&line, 1);
        events.send("the other's turn ends").unwrap();
        drop(turn);
        assert_eq!(reader.join().unwrap(), 7);
        drop(events);
        assert_eq!(log.iter().collect::<Vec<_>>(), ["the other's turn ends", "put back", "went on"]);
    }

    #[test]
    fn a_turn_that_is_not_lent_is_kept_while_the_thread_waits() {
        let line: Arc<Line> = Arc::default();
        let _turn = line.take();
        assert!(lend(|| line.take_unless(&AtomicBool::new(true)).is_none()));
    }

    #[test]
    fn turns_are_served_in_order_of_arrival() {
        let line: Arc<Line> = Arc::default();
        let turn = line.take();
        let (events, log) = mpsc::channel();
        let threads: Vec<_> = (0..4)
            .map(|place| {
                let (line, events) = (line.clone(), events.clone());
                let waiting = thread::spawn({
                    let line = line.clone();
                    move || {
                        let _turn = line.take();
                        events.send(place).unwrap();
                    }
                });
                until_waiting(&line, place + 1);
                waiting
            })
            .collect();
        drop(turn);
        for waiting in threads {
            waiting.join().unwrap();
        }
        drop(events);
        assert_eq!(log.iter().collect::<Vec<_>>(), [0, 1, 2, 3]);
    }

    #[test]
    fn a_caller_that_gave_up_leaves_the_line_and_the_next_one_is_served() {
        let line: Arc<Line> = Arc::default();
        let turn = line.take();
        let cancelled = Arc::new(AtomicBool::new(false));
        let gave_up = thread::spawn({
            let (line, cancelled) = (line.clone(), cancelled.clone());
            move || line.take_unless(&cancelled).is_none()
        });
        until_waiting(&line, 1);
        let next = thread::spawn({
            let line = line.clone();
            move || line.take_unless(&AtomicBool::new(false)).is_some()
        });
        until_waiting(&line, 2);
        cancelled.store(true, Ordering::Relaxed);
        assert!(gave_up.join().unwrap());
        until_waiting(&line, 1);
        drop(turn);
        assert!(next.join().unwrap());
        assert_eq!(line.state().turn, None);
    }

    #[test]
    fn a_thread_that_panics_gives_its_turn_back_even_while_it_was_lent() {
        let line: Arc<Line> = Arc::default();
        for lent in [false, true] {
            let (put_back, came_back) = mpsc::channel();
            let panicked = thread::spawn({
                let line = line.clone();
                move || {
                    let mut turn = line.take();
                    if lent {
                        turn.lend_while_waiting(move || put_back.send(()).unwrap());
                    }
                    lend(|| panic!("the wait failed"))
                }
            });
            let outcome: Result<(), _> = panicked.join();
            assert!(outcome.is_err());
            assert_eq!(came_back.iter().count(), usize::from(lent));
            assert_eq!(line.state().turn, None);
        }
    }

    #[test]
    fn what_puts_the_turn_back_is_let_go_while_the_turn_is_still_taken() {
        struct Kept(Arc<Line>, Rc<Cell<bool>>);
        impl Drop for Kept {
            fn drop(&mut self) {
                self.1.set(self.0.state().turn.is_some());
            }
        }
        let line: Arc<Line> = Arc::default();
        let taken = Rc::new(Cell::new(false));
        let mut turn = line.take();
        let kept = Kept(line.clone(), taken.clone());
        turn.lend_while_waiting(move || _ = &kept);
        drop(turn);
        assert!(taken.get());
        assert_eq!(line.state().turn, None);
    }
}
