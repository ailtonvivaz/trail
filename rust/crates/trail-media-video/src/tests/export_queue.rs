use std::sync::{Arc, Mutex};

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::{VideoExportSlots, run_in};

#[tokio::test]
async fn never_more_than_the_limit_at_once_and_every_one_runs() {
    let slots = Arc::new(VideoExportSlots::new(2));
    let running = Arc::new(Mutex::new((0, 0)));
    let tasks: Vec<_> = (0..12)
        .map(|index| {
            let (slots, running) = (slots.clone(), running.clone());
            tokio::spawn(async move {
                run_in(&slots, move |_| {
                    {
                        let mut running = running.lock().unwrap();
                        running.0 += 1;
                        running.1 = running.1.max(running.0);
                    }
                    std::thread::yield_now();
                    running.lock().unwrap().0 -= 1;
                    Ok(index)
                })
                .await
            })
        })
        .collect();

    let mut done = Vec::new();
    for task in tasks {
        done.push(task.await.unwrap().unwrap());
    }
    done.sort_unstable();

    assert_eq!(done, (0..12).collect::<Vec<_>>());
    assert!(running.lock().unwrap().1 <= 2);
}

#[tokio::test]
async fn one_cancelled_in_the_line_leaves_it_without_running_and_the_next_gets_its_turn() {
    let slots = Arc::new(VideoExportSlots::new(1));
    let turn = slots.take().await.unwrap();
    let ran = Arc::new(Mutex::new(Vec::new()));
    let queue = |name: &'static str| {
        let (slots, ran) = (slots.clone(), ran.clone());
        tokio::spawn(async move {
            run_in(&slots, move |_| {
                ran.lock().unwrap().push(name);
                Ok(())
            })
            .await
        })
    };
    let cancelled = queue("cancelled");
    while slots.waiting() < 1 {
        tokio::task::yield_now().await;
    }
    let next = queue("next");
    while slots.waiting() < 2 {
        tokio::task::yield_now().await;
    }

    cancelled.abort();
    assert!(cancelled.await.unwrap_err().is_cancelled());
    drop(turn);
    next.await.unwrap().unwrap();

    assert_eq!(*ran.lock().unwrap(), ["next"]);
}

#[tokio::test]
async fn an_export_that_fails_gives_its_turn_back() {
    let slots = VideoExportSlots::new(1);
    let failure = TrailError::new(TrailErrorCode::Internal, "failed");

    let failed: TrailResult<()> = run_in(&slots, {
        let failure = failure.clone();
        move |_| Err(failure)
    })
    .await;

    assert_eq!(failed, Err(failure));
    assert_eq!(run_in(&slots, |_| Ok(1)).await, Ok(1));
}
