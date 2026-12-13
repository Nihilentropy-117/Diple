//! Turns word timestamps into sentence-aligned snip boundaries. Pure logic, no I/O.

use crate::model::Word;

/// A pause this long counts as a sentence break even without punctuation.
const GAP_BREAK_S: f64 = 1.5;
/// How far a boundary may move away from the raw target to reach a sentence edge.
const MAX_STRETCH_S: f64 = 20.0;

const ABBREVIATIONS: &[&str] = &[
    "mr", "mrs", "ms", "dr", "st", "vs", "etc", "jr", "sr", "prof", "gen", "col", "lt", "sgt",
    "mt", "ft", "e.g", "i.e", "u.s", "a.m", "p.m", "inc", "ltd", "co",
];

#[derive(Debug, Clone, PartialEq)]
pub struct Sentence {
    pub start: f64,
    pub end: f64,
    /// Inclusive word indices.
    pub first: usize,
    pub last: usize,
    /// False when the sentence only ended because the transcript ran out.
    pub terminated: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Selection {
    pub start_s: f64,
    pub end_s: f64,
    pub text: String,
}

fn ends_sentence(word: &str) -> bool {
    let trimmed = word.trim_end_matches(['"', '\'', '\u{201d}', '\u{2019}', ')', ']']);
    let Some(last) = trimmed.chars().last() else {
        return false;
    };
    match last {
        '!' | '?' | '\u{2026}' => true,
        '.' => {
            let stem = trimmed.trim_end_matches('.');
            let bare = stem.trim_start_matches(['"', '\'', '\u{201c}', '\u{2018}', '(', '[']);
            if bare.is_empty() {
                return true; // "..." on its own
            }
            // Initials such as "J." and known abbreviations do not end a sentence.
            let mut chars = bare.chars();
            if let (Some(c), None) = (chars.next(), chars.next()) {
                if c.is_alphabetic() && c.is_uppercase() && c != 'I' {
                    return false;
                }
            }
            !ABBREVIATIONS.contains(&bare.to_lowercase().as_str())
        }
        _ => false,
    }
}

pub fn sentences(words: &[Word]) -> Vec<Sentence> {
    let mut out = Vec::new();
    let mut first = 0usize;
    for (i, w) in words.iter().enumerate() {
        let gap_after = words
            .get(i + 1)
            .map(|n| n.s - w.e >= GAP_BREAK_S)
            .unwrap_or(false);
        let is_last = i + 1 == words.len();
        let punct = ends_sentence(&w.w);
        if punct || gap_after || is_last {
            out.push(Sentence {
                start: words[first].s,
                end: w.e,
                first,
                last: i,
                terminated: punct || gap_after,
            });
            first = i + 1;
        }
    }
    out
}

/// Whisper occasionally stutters at a pause, emitting the closing word of a sentence twice with the
/// second copy squeezed into a sliver of time. Drop those copies; real repetition ("no, no") lasts longer.
pub fn drop_stutters(words: &mut Vec<Word>) {
    let mut i = 1;
    while i < words.len() {
        let (prev, cur) = (&words[i - 1], &words[i]);
        let sliver = cur.e - cur.s <= 0.15 && cur.s - prev.e <= 0.05;
        if sliver && cur.w == prev.w && ends_sentence(&cur.w) {
            words.remove(i);
        } else {
            i += 1;
        }
    }
}

/// Words that fall inside `[start, end]`, joined into readable text.
pub fn text_between(words: &[Word], start: f64, end: f64) -> String {
    const EPS: f64 = 0.05;
    let mut out = String::new();
    for w in words {
        let mid = (w.s + w.e) / 2.0;
        if mid >= start - EPS && mid <= end + EPS {
            let t = w.w.trim();
            if t.is_empty() {
                continue;
            }
            if !out.is_empty() {
                out.push(' ');
            }
            out.push_str(t);
        }
    }
    out
}

/// Pick boundaries for a snip.
///
/// `press` is when the button was pressed, `capture` how far back the listener wants to reach.
/// The start snaps back to the beginning of the sentence in progress at `press - capture`; the end
/// runs forward to finish the sentence in progress at `press`. Returns `None` when there is no
/// usable speech, so the caller can fall back to raw times.
pub fn select(words: &[Word], press: f64, capture: f64) -> Option<Selection> {
    if words.is_empty() {
        return None;
    }
    let sents = sentences(words);
    let target = press - capture;

    // Start: the first sentence still running at (or beginning after) the target.
    let start_sent = sents.iter().find(|s| s.end > target)?;
    if start_sent.start >= press {
        return None; // every remaining word came after the press
    }
    let start = if start_sent.start >= target - MAX_STRETCH_S {
        start_sent.start
    } else {
        // Run-on stretch with no sentence edge nearby: start at the first word past the target.
        words[start_sent.first..=start_sent.last]
            .iter()
            .find(|w| w.s >= target)
            .map(|w| w.s)
            .unwrap_or(start_sent.start)
    };

    // End: finish the sentence being spoken at the press, if it finishes soon enough.
    let (idx, press_sent) = sents.iter().enumerate().rfind(|(_, s)| s.start <= press)?;
    let finishes_soon = press_sent.terminated && press_sent.end - press <= MAX_STRETCH_S;
    let end = if press_sent.end <= press || finishes_soon {
        press_sent.end
    } else {
        let prev_end = idx
            .checked_sub(1)
            .map(|i| sents[i].end)
            .filter(|e| *e > start);
        prev_end.unwrap_or_else(|| {
            words
                .iter()
                .rev()
                .find(|w| w.e <= press && w.e > start)
                .map(|w| w.e)
                .unwrap_or(press)
        })
    };

    if end <= start {
        return None;
    }
    let text = text_between(words, start, end);
    if text.is_empty() {
        return None;
    }
    Some(Selection {
        start_s: start,
        end_s: end,
        text,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build words from "text@start" pairs, each lasting 0.4 s unless the next one starts sooner.
    fn words(spec: &[(&str, f64)]) -> Vec<Word> {
        spec.iter()
            .enumerate()
            .map(|(i, (w, s))| {
                let next = spec.get(i + 1).map(|n| n.1).unwrap_or(s + 0.4);
                Word {
                    w: w.to_string(),
                    s: *s,
                    e: (s + 0.4).min(next),
                }
            })
            .collect()
    }

    fn sample() -> Vec<Word> {
        words(&[
            ("Earlier", 0.0),
            ("stuff.", 0.5),
            ("The", 10.0),
            ("quote", 10.5),
            ("starts", 11.0),
            ("here.", 11.5),
            ("It", 12.2),
            ("keeps", 12.7),
            ("going", 13.2),
            ("until", 13.7),
            ("now.", 14.2),
            ("Next", 15.0),
            ("thought", 15.5),
            ("begins.", 16.0),
        ])
    }

    #[test]
    fn splits_on_punctuation_and_gaps() {
        let s = sentences(&sample());
        assert_eq!(s.len(), 4);
        assert_eq!((s[0].first, s[0].last), (0, 1));
        assert_eq!((s[1].first, s[1].last), (2, 5));
        assert!(s.iter().all(|x| x.terminated));
    }

    #[test]
    fn abbreviations_and_initials_do_not_split() {
        let w = words(&[
            ("Dr.", 0.0),
            ("J.", 0.4),
            ("Smith", 0.8),
            ("said", 1.2),
            ("no.", 1.6),
            ("Why?", 2.0),
        ]);
        let s = sentences(&w);
        assert_eq!(s.len(), 2);
        assert_eq!(s[0].last, 4);
    }

    #[test]
    fn pause_without_punctuation_splits() {
        let w = words(&[("one", 0.0), ("two", 0.4), ("three", 3.0), ("four", 3.4)]);
        let s = sentences(&w);
        assert_eq!(s.len(), 2);
        assert!(s[0].terminated);
        assert!(!s[1].terminated);
    }

    #[test]
    fn press_mid_sentence_finishes_the_sentence() {
        // Pressed at 13.4 ("going"), wanting the last 3 seconds.
        let sel = select(&sample(), 13.4, 3.0).unwrap();
        assert_eq!(sel.start_s, 10.0);
        assert!((sel.end_s - 14.6).abs() < 1e-9);
        assert_eq!(sel.text, "The quote starts here. It keeps going until now.");
    }

    #[test]
    fn press_in_a_gap_ends_at_the_previous_sentence() {
        let sel = select(&sample(), 14.8, 2.0).unwrap();
        assert_eq!(sel.start_s, 12.2);
        assert!((sel.end_s - 14.6).abs() < 1e-9);
        assert_eq!(sel.text, "It keeps going until now.");
    }

    #[test]
    fn unfinished_sentence_at_window_edge_is_dropped() {
        // Transcript stops mid-sentence after the press.
        let w = words(&[
            ("Done", 0.0),
            ("here.", 0.4),
            ("And", 1.0),
            ("then", 1.4),
            ("we", 1.8),
        ]);
        let sel = select(&w, 1.5, 5.0).unwrap();
        assert_eq!(sel.text, "Done here.");
    }

    #[test]
    fn run_on_speech_starts_near_the_target() {
        // 60 s of unpunctuated words, one every half second.
        let spec: Vec<(String, f64)> = (0..120)
            .map(|i| (format!("w{i}"), i as f64 * 0.5))
            .collect();
        let refs: Vec<(&str, f64)> = spec.iter().map(|(w, s)| (w.as_str(), *s)).collect();
        let w = words(&refs);
        let sel = select(&w, 58.0, 10.0).unwrap();
        assert_eq!(sel.start_s, 48.0);
        assert!(sel.end_s <= 58.0 && sel.end_s > 57.0);
    }

    #[test]
    fn no_speech_before_press_returns_none() {
        assert!(select(&[], 10.0, 5.0).is_none());
        let w = words(&[("Later.", 50.0)]);
        assert!(select(&w, 10.0, 5.0).is_none());
        let old = words(&[("Ancient.", 0.0)]);
        assert!(select(&old, 100.0, 5.0).is_none());
    }

    #[test]
    fn stutter_is_dropped_but_real_repeats_stay() {
        let mut w = vec![
            Word {
                w: "next".into(),
                s: 51.96,
                e: 52.08,
            },
            Word {
                w: "address.".into(),
                s: 52.08,
                e: 52.42,
            },
            Word {
                w: "address.".into(),
                s: 52.42,
                e: 52.52,
            },
            Word {
                w: "No.".into(),
                s: 53.0,
                e: 53.4,
            },
            Word {
                w: "No.".into(),
                s: 53.5,
                e: 53.9,
            },
        ];
        drop_stutters(&mut w);
        let got: Vec<&str> = w.iter().map(|x| x.w.as_str()).collect();
        assert_eq!(got, ["next", "address.", "No.", "No."]);
    }

    #[test]
    fn text_between_uses_word_midpoints() {
        let w = sample();
        assert_eq!(text_between(&w, 12.2, 13.0), "It keeps");
    }
}
