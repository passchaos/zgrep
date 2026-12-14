//! Compare prepared UTF-8 search slices without file I/O or printer timing.

use std::env;
use std::ffi::OsString;
use std::fs;
use std::hint::black_box;
use std::io::{self, Write};
use std::process::ExitCode;
use std::time::Instant;

use grep_matcher::Matcher;
use grep_regex::{RegexMatcher, RegexMatcherBuilder};
use grep_searcher::{BinaryDetection, Searcher, SearcherBuilder, Sink, SinkMatch};

#[derive(Clone, Copy)]
struct Mode {
    name: &'static str,
    patterns: &'static [&'static str],
    fixed_strings: bool,
    case_insensitive: bool,
}

const MODES: [Mode; 9] = [
    Mode {
        name: "literal-rare",
        patterns: &["needle"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "literal-dense",
        patterns: &["alpha"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "literal-absent",
        patterns: &["zgrep_absent_marker"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "literal-multi",
        patterns: &["needle", "token"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "multi-absent-first",
        patterns: &["__absent_marker__", "needle"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "regex-dense",
        patterns: &["token[0-9]+"],
        fixed_strings: false,
        case_insensitive: false,
    },
    Mode {
        name: "unicode-literal",
        patterns: &["猫"],
        fixed_strings: true,
        case_insensitive: false,
    },
    Mode {
        name: "unicode-regex",
        patterns: &["猫|café"],
        fixed_strings: false,
        case_insensitive: false,
    },
    Mode {
        name: "unicode-fold",
        patterns: &["élan", "σ", "k"],
        fixed_strings: true,
        case_insensitive: true,
    },
];

#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct Counts {
    matched_lines: u64,
    matches: u64,
}

impl Counts {
    fn write_json(&self, output: &mut impl Write) -> io::Result<()> {
        write!(
            output,
            "{{\"matched_lines\":{},\"matches\":{}}}",
            self.matched_lines, self.matches
        )
    }
}

struct CountSink<'m> {
    matcher: &'m RegexMatcher,
    counts: Counts,
}

impl<'m> CountSink<'m> {
    fn new(matcher: &'m RegexMatcher) -> Self {
        Self {
            matcher,
            counts: Counts::default(),
        }
    }
}

impl Sink for CountSink<'_> {
    type Error = io::Error;

    fn matched(&mut self, _: &Searcher, mat: &SinkMatch<'_>) -> Result<bool, Self::Error> {
        self.counts.matched_lines += mat.lines().count() as u64;
        let counts = &mut self.counts;
        self.matcher.find_iter(mat.bytes(), |_| {
            counts.matches += 1;
            true
        })?;
        Ok(true)
    }
}

struct Sample {
    ns: u128,
    counts: Counts,
}

#[derive(Default)]
struct Report {
    mode: Option<Mode>,
    bytes: usize,
    iterations: usize,
    warmup: Option<Counts>,
    expected: Option<Counts>,
    samples: Vec<Sample>,
    error: Option<&'static str>,
}

impl Report {
    fn write_json(&self, output: &mut impl Write) -> io::Result<()> {
        write!(output, "{{\"mode\":")?;
        match self.mode {
            Some(mode) => write!(output, "\"{}\"", mode.name)?,
            None => write!(output, "null")?,
        }
        write!(
            output,
            ",\"bytes\":{},\"iterations\":{},\"samples\":[",
            self.bytes, self.iterations
        )?;
        for (index, sample) in self.samples.iter().enumerate() {
            if index != 0 {
                write!(output, ",")?;
            }
            write!(
                output,
                "{{\"ns\":{},\"matched_lines\":{},\"matches\":{}}}",
                sample.ns, sample.counts.matched_lines, sample.counts.matches
            )?;
        }
        write!(output, "],\"warmup\":")?;
        match self.warmup {
            Some(counts) => counts.write_json(output)?,
            None => write!(output, "null")?,
        }
        write!(output, ",\"expected\":")?;
        match self.expected {
            Some(counts) => counts.write_json(output)?,
            None => write!(output, "null")?,
        }
        write!(output, ",\"error\":")?;
        match self.error {
            Some(error) => write!(output, "\"{}\"", error)?,
            None => write!(output, "null")?,
        }
        writeln!(output, "}}")?;
        output.flush()
    }
}

struct Failure {
    code: &'static str,
    detail: String,
}

impl Failure {
    fn new(code: &'static str, detail: impl std::fmt::Display) -> Self {
        Self {
            code,
            detail: detail.to_string(),
        }
    }
}

fn expected_environment(name: &str) -> Result<Option<u64>, Failure> {
    match env::var(name) {
        Ok(value) => value
            .parse::<u64>()
            .map(Some)
            .map_err(|_| Failure::new("invalid_expected_count", format!("{name} must be a u64"))),
        Err(env::VarError::NotPresent) => Ok(None),
        Err(error) => Err(Failure::new("invalid_expected_count", error)),
    }
}

fn verify_counts(actual: Counts, expected: Counts, phase: &str) -> Result<(), Failure> {
    if actual != expected {
        return Err(Failure::new(
            "count_mismatch",
            format!(
                "{phase}: expected lines={} matches={}, got lines={} matches={}",
                expected.matched_lines, expected.matches, actual.matched_lines, actual.matches
            ),
        ));
    }
    Ok(())
}

fn benchmark(args: &[OsString], report: &mut Report) -> Result<(), Failure> {
    if args.len() != 3 {
        return Err(Failure::new(
            "invalid_arguments",
            "usage: binary FILE MODE ITERATIONS (ITERATIONS >= 5), or binary --version",
        ));
    }
    let mode = MODES
        .iter()
        .copied()
        .find(|mode| args[1].to_str() == Some(mode.name))
        .ok_or_else(|| {
            Failure::new(
                "invalid_mode",
                "MODE must be one of the nine named workloads",
            )
        })?;
    report.mode = Some(mode);
    let iterations = args[2]
        .to_str()
        .and_then(|value| value.parse::<usize>().ok())
        .filter(|&value| value >= 5)
        .ok_or_else(|| Failure::new("invalid_iterations", "ITERATIONS must be an integer >= 5"))?;
    report.iterations = iterations;
    let expected_lines = expected_environment("ZGREP_BENCH_EXPECTED_LINES")?;
    let expected_matches = expected_environment("ZGREP_BENCH_EXPECTED_MATCHES")?;
    if expected_lines.is_some() != expected_matches.is_some() {
        return Err(Failure::new(
            "incomplete_oracle",
            "both expected-count environment variables must be provided",
        ));
    }

    let data = fs::read(&args[0]).map_err(|error| Failure::new("read_error", error))?;
    report.bytes = data.len();
    std::str::from_utf8(&data).map_err(|error| Failure::new("invalid_utf8", error))?;
    let matcher = RegexMatcherBuilder::new()
        .line_terminator(Some(b'\n'))
        .fixed_strings(mode.fixed_strings)
        .case_insensitive(mode.case_insensitive)
        .build_many(mode.patterns)
        .map_err(|error| Failure::new("compile_error", error))?;
    let mut searcher = SearcherBuilder::new()
        .line_number(false)
        .multi_line(false)
        .binary_detection(BinaryDetection::none())
        .bom_sniffing(false)
        .encoding(None)
        .build();

    let mut warmup = CountSink::new(&matcher);
    let warmup_result = searcher.search_slice(&matcher, black_box(data.as_slice()), &mut warmup);
    report.warmup = Some(warmup.counts);
    warmup_result.map_err(|error| Failure::new("search_error", error))?;
    let expected = Counts {
        matched_lines: expected_lines.unwrap_or(warmup.counts.matched_lines),
        matches: expected_matches.unwrap_or(warmup.counts.matches),
    };
    report.expected = Some(expected);
    verify_counts(warmup.counts, expected, "warmup")?;

    for iteration in 0..iterations {
        let mut sink = CountSink::new(&matcher);
        let input = black_box(data.as_slice());
        let started = Instant::now();
        let result = searcher.search_slice(&matcher, input, &mut sink);
        let ns = started.elapsed().as_nanos();
        report.samples.push(Sample {
            ns,
            counts: sink.counts,
        });
        result.map_err(|error| Failure::new("search_error", error))?;
        verify_counts(sink.counts, expected, &format!("iteration {iteration}"))?;
    }
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.len() == 1 && args[0].to_str() == Some("--version") {
        println!("{} {}", env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    let mut report = Report::default();
    let status = match benchmark(&args, &mut report) {
        Ok(()) => ExitCode::SUCCESS,
        Err(failure) => {
            report.error = Some(failure.code);
            eprintln!("{}: {}", failure.code, failure.detail);
            ExitCode::from(2)
        }
    };
    if let Err(error) = report.write_json(&mut io::BufWriter::new(io::stdout().lock())) {
        eprintln!("output_error: {error}");
        return ExitCode::from(2);
    }
    status
}
