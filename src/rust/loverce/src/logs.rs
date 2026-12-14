//! `loverce logs`: the launcher's log, as it happens.
//!
//! Nothing here asks the launcher whether there is anything new. Whichever
//! state logs a line hands it to the state that serves RPC, and that one
//! writes it to this connection; this just reads.
//!
//! READING AND PRINTING ARE SEPARATE, on purpose. The launcher finds a
//! follower that has gone by its heartbeats: every batch is answered as it
//! is read, and a follower that stops answering is closed. But a follower's
//! output can stop for reasons that have nothing to do with it being gone -
//! a pager that is not scrolling, a paused terminal - and one that read
//! only when it could print would look dead for as long. So one thread
//! reads and answers, whatever happens to the output, and the other prints
//! what it can.

use std::collections::VecDeque;
use std::io::Write;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use clap::Args;
use loverce_proto::{Error, LogBatch};

use crate::{Connection, Failure, Outcome};

/// Batches kept for an output that is not taking them. Past this the oldest
/// are dropped and counted, so a pager left alone overnight costs a bounded
/// amount of memory and says what it skipped.
const WAITING_BATCHES: usize = 1024;

#[derive(Args)]
pub struct LogsArgs {
    #[command(flatten)]
    connection: Connection,
    /// Print what the launcher is holding and stop, instead of following
    #[arg(long)]
    once: bool,
    /// Only lines after this line number, instead of everything the launcher holds
    #[arg(long, value_name = "LINE")]
    from: Option<u64>,
    /// Number each line, as the launcher numbers them
    #[arg(long)]
    numbers: bool,
}

/// What a batch puts on the terminal, given the last line already printed:
/// its lines, and a note when lines between the two are gone.
pub fn render(batch: &LogBatch, after: u64, numbers: bool) -> (Vec<String>, Option<String>) {
    let missed = batch.missed(after);
    let note = (missed > 0).then(|| format!("-- {missed} line(s) are missing here --"));
    let lines = batch
        .lines
        .iter()
        .enumerate()
        .map(|(index, line)| {
            if numbers {
                format!("{:>6}  {line}", batch.first + index as u64)
            } else {
                line.clone()
            }
        })
        .collect();
    (lines, note)
}

/// What the reading thread has for the printing one.
#[derive(Default)]
pub struct Waiting {
    batches: VecDeque<LogBatch>,
    /// Why reading stopped, once it has.
    ended: Option<Failure>,
}

impl Waiting {
    /// Take a batch in. When the output has fallen too far behind, the
    /// oldest batch goes; the numbers of the next one printed show the gap.
    pub fn push(&mut self, batch: LogBatch) {
        // A keepalive has nothing to print.
        if batch.lines.is_empty() && batch.end.is_none() {
            return;
        }
        if self.batches.len() >= WAITING_BATCHES {
            self.batches.pop_front();
        }
        self.batches.push_back(batch);
    }
}

/// How long the launcher may be silent before it counts as lost: it writes
/// at least every `keepalive`, so two of those and a margin.
pub fn silence(keepalive: Option<f64>) -> Duration {
    Duration::from_secs_f64(2.0 * keepalive.unwrap_or(25.0) + 20.0)
}

pub fn logs(args: LogsArgs) -> Outcome {
    let mut client = args.connection.client(30.0);
    let mut after = args.from.unwrap_or(0);
    let stdout = std::io::stdout();
    let show = |batch: &LogBatch, after: &mut u64| {
        let (lines, note) = render(batch, *after, args.numbers);
        if let Some(note) = note {
            eprintln!("{note}");
        }
        let mut out = stdout.lock();
        for line in lines {
            let _ = writeln!(out, "{line}");
        }
        // Piped output is block-buffered, and a follower must not sit on
        // lines it has already been given.
        let _ = out.flush();
        *after = batch.last.max(*after);
    };

    if args.once {
        show(&client.tail_logs(args.from)?, &mut after);
        return Ok(());
    }

    let opening = client.subscribe_logs(args.from, None)?;
    let quiet = silence(opening.keepalive);
    show(&opening, &mut after);

    let shared = Arc::new((Mutex::new(Waiting::default()), Condvar::new()));
    let reader = Arc::clone(&shared);
    std::thread::spawn(move || {
        let (waiting, wake) = &*reader;
        let ended = loop {
            match client.next_log(quiet) {
                Ok(Some(batch)) => {
                    let reason = batch.end.clone();
                    waiting.lock().unwrap().push(batch);
                    wake.notify_one();
                    if let Some(reason) = reason {
                        break Failure::Refused(format!(
                            "the launcher stopped sending the log: {reason}"
                        ));
                    }
                }
                Ok(None) => {
                    break Failure::Protocol(Error::Transport {
                        message: format!(
                            "the launcher sent nothing for {:.0} s, not even its keepalive: \
                             the title was closed, the console slept, or the network went",
                            quiet.as_secs_f64()
                        ),
                        request: None,
                    })
                }
                Err(error) => break Failure::Protocol(error),
            }
        };
        waiting.lock().unwrap().ended = Some(ended);
        wake.notify_one();
    });

    let (waiting, wake) = &*shared;
    loop {
        let (batches, ended) = {
            let mut held = wake
                .wait_while(waiting.lock().unwrap(), |held| {
                    held.batches.is_empty() && held.ended.is_none()
                })
                .unwrap();
            (std::mem::take(&mut held.batches), held.ended.take())
        };
        // Printed outside the lock: this is the part that may block.
        for batch in &batches {
            show(batch, &mut after);
        }
        if let Some(failure) = ended {
            return Err(failure);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn batch(first: u64, last: u64, lines: &[&str]) -> LogBatch {
        LogBatch {
            first,
            last,
            held: lines.len() as u64,
            lines: lines.iter().map(|line| line.to_string()).collect(),
            end: None,
            keepalive: None,
        }
    }

    #[test]
    fn lines_print_as_they_came_unless_numbers_were_asked_for() {
        let batch = batch(7, 8, &["a", "b"]);
        assert_eq!(render(&batch, 6, false).0, vec!["a", "b"]);
        assert_eq!(render(&batch, 6, true).0, vec!["     7  a", "     8  b"]);
    }

    #[test]
    fn a_gap_is_reported_and_only_when_there_is_one() {
        assert_eq!(render(&batch(7, 8, &["a", "b"]), 6, false).1, None);
        // Nothing read yet: whatever the launcher dropped before this
        // started is not this reader's gap.
        assert_eq!(render(&batch(900, 901, &["a", "b"]), 0, false).1, None);
        let note = render(&batch(20, 24, &["x"; 5]), 4, false).1.unwrap();
        assert!(note.contains("15 line(s)"), "{note}");
    }

    #[test]
    fn an_empty_batch_prints_nothing_and_says_nothing() {
        let (lines, note) = render(&batch(9, 8, &[]), 8, true);
        assert!(lines.is_empty() && note.is_none());
    }

    #[test]
    fn an_output_that_stopped_taking_lines_costs_a_bounded_amount() {
        let mut waiting = Waiting::default();
        // Keepalives are answered by the reader and never wait to be printed.
        waiting.push(batch(1, 0, &[]));
        assert!(waiting.batches.is_empty());
        for number in 1..=(WAITING_BATCHES as u64 + 10) {
            waiting.push(batch(number, number, &["line"]));
        }
        assert_eq!(waiting.batches.len(), WAITING_BATCHES);
        // The oldest went. What is printed next starts at 11, and printing
        // it after line 0 was the last one shown reports the ten in between.
        let next = waiting.batches.front().unwrap();
        assert_eq!(next.first, 11);
        assert!(render(next, 5, false).1.unwrap().contains("5 line(s)"));
        // A subscription the launcher ended is kept even though it is empty:
        // its reason has to reach the terminal.
        let mut last = batch(12, 11, &[]);
        last.end = Some("displaced by a newer follower".into());
        waiting.push(last);
        assert!(waiting.batches.back().unwrap().end.is_some());
    }

    #[test]
    fn silence_is_measured_against_the_keepalive_the_launcher_named() {
        assert_eq!(silence(None), Duration::from_secs(70));
        assert_eq!(silence(Some(2.0)), Duration::from_secs(24));
    }
}
