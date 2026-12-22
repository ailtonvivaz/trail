//! A caption that does not fit two lines, said in several: what each one says and when.

use crate::CGSize;
use crate::video_caption::VideoCaption;
use crate::video_caption_parts::{parts, split};
use crate::video_caption_strips::{Layout, MAXIMUM_CAPTION_LINES};

pub(super) const ACCOUNT: &str = "Conta Example, Inicie a sessão para acessar seus dados na nuvem, a loja de apps, \
                                  serviços e mais. Botão";

fn layout() -> Layout {
    Layout::new(CGSize { width: 1_206.0, height: 2_622.0 })
}

fn parts_of(text: &str, start: f64, end: f64, whole_end: Option<f64>) -> Vec<VideoCaption> {
    parts(&VideoCaption { text: text.to_owned(), start, end, whole_end }, &layout())
}

fn words(text: &str) -> Vec<&str> {
    text.split(' ').filter(|word| !word.is_empty()).collect()
}

#[test]
fn a_caption_that_fits_stays_one_at_its_own_times() {
    assert_eq!(parts_of("Geral, Botão", 1.0, 2.0, None), [VideoCaption::new("Geral, Botão", 1.0, 2.0)]);
}

#[test]
fn every_word_is_kept_in_order_each_part_within_two_lines() {
    let repeated = "Toque duas vezes para abrir o cartão de embarque. ".repeat(12);
    let endless =
        "Uma frase longa sem pausa nenhuma que continua até passar do que cabe nas duas linhas da faixa desenhada";
    for text in [ACCOUNT, repeated.as_str(), endless] {
        let texts = split(text, &layout());
        assert!(texts.len() > 1);
        assert_eq!(texts.iter().flat_map(|part| words(part)).collect::<Vec<_>>(), words(text));
        for part in &texts {
            assert!(layout().lines(part).len() <= MAXIMUM_CAPTION_LINES, "{part}");
        }
    }
}

#[test]
fn the_parts_are_even_the_last_one_is_not_a_stray_word() {
    // One word more than two lines take, so filling the first part would leave it alone.
    let mut said: Vec<&str> = Vec::new();
    while layout().lines(&said.join(" ")).len() <= MAXIMUM_CAPTION_LINES {
        said.push("palavra");
    }
    let texts = split(&said.join(" "), &layout());
    assert_eq!(texts.len(), 2);
    let counts: Vec<usize> = texts.iter().map(|part| words(part).len()).collect();
    assert!(counts[0].abs_diff(counts[1]) <= 1, "{counts:?}");
}

#[test]
fn a_part_ends_at_a_pause_when_one_is_near_the_middle() {
    let texts = split(
        "Inicie a sessão para acessar seus dados na nuvem, depois toque duas vezes para abrir os serviços da conta",
        &layout(),
    );
    assert_eq!(texts.first().map(String::as_str), Some("Inicie a sessão para acessar seus dados na nuvem,"));
}

#[test]
fn text_without_spaces_is_split_too_with_nothing_lost() {
    for text in ["轻点两次以打开登机牌。".repeat(10), "a1b2c3d4".repeat(30)] {
        let texts = split(&text, &layout());
        assert!(texts.len() > 1);
        assert_eq!(texts.concat(), text);
        assert!(texts.iter().all(|part| layout().lines(part).len() <= MAXIMUM_CAPTION_LINES));
    }
}

#[test]
fn an_announcement_of_any_length_is_split_without_holding_the_export() {
    let text = "palavra curta, ".repeat(20_000);
    let texts = split(&text, &layout());
    assert_eq!(texts.iter().flat_map(|part| words(part)).collect::<Vec<_>>(), words(&text));
}

#[test]
fn a_phrase_said_to_its_end_shares_its_time_by_length() {
    let parts = parts_of(ACCOUNT, 2.0, 10.0, None);
    assert!(parts.len() > 1);
    assert_eq!(parts.first().map(|part| part.start), Some(2.0));
    assert_eq!(parts.last().map(|part| part.end), Some(10.0));
    for pair in parts.windows(2) {
        assert_eq!(pair[0].end, pair[1].start);
    }
    let total: usize = parts.iter().map(|part| part.text.chars().count()).sum();
    for part in &parts {
        let share = 8.0 * part.text.chars().count() as f64 / total as f64;
        assert!(((part.end - part.start) - share).abs() < 0.001);
    }
}

#[test]
fn a_phrase_cut_short_keeps_the_voices_pace_and_ends_at_the_cut() {
    let whole = parts_of(ACCOUNT, 0.0, 8.0, None);
    let second = &whole[1];
    // Cut while the first part is said, and one second into the second.
    assert_eq!(parts_of(ACCOUNT, 0.0, 1.0, Some(8.0)), [VideoCaption::new(whole[0].text.clone(), 0.0, 1.0)]);
    assert_eq!(
        parts_of(ACCOUNT, 0.0, second.start + 1.0, Some(8.0)),
        [
            VideoCaption::new(whole[0].text.clone(), 0.0, second.start),
            VideoCaption::new(second.text.clone(), second.start, second.start + 1.0),
        ]
    );
}

#[test]
fn a_part_the_voice_only_just_reached_before_the_cut_does_not_flash() {
    let whole = parts_of(ACCOUNT, 0.0, 8.0, None);
    let second = &whole[1];
    assert_eq!(
        parts_of(ACCOUNT, 0.0, second.start + 0.1, Some(8.0)),
        [VideoCaption::new(whole[0].text.clone(), 0.0, second.start + 0.1)]
    );
}
