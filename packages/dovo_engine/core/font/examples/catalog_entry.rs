//! Prints the font catalog lines of a font file, one per face (see `dovo_font::catalog`); the
//! catalog generator (`tool/font/gen_catalog.py`) runs it over a font source.
//!
//!     catalog_entry <class or -> <path at the source> <font file>…
//!
//! Each file is given as the path it has at its source followed by the local file, so the
//! arguments after the class come in pairs.

use dovo_font::catalog::Entry;
use dovo_font::matching::Class;
use dovo_font::{Font, container, sfnt};
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() < 3 || args.len().is_multiple_of(2) {
        eprintln!("usage: catalog_entry <class or -> (<path at the source> <font file>)…");
        return ExitCode::FAILURE;
    }
    let class = match args[0].as_str() {
        "-" => None,
        c => match Class::parse(c) {
            Some(c) => Some(c),
            None => {
                eprintln!("unknown class {c}");
                return ExitCode::FAILURE;
            }
        },
    };
    let mut out = String::new();
    for pair in args[1..].chunks(2) {
        let (source, path) = (&pair[0], &pair[1]);
        let raw = match std::fs::read(path) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("{path}: {e}");
                return ExitCode::FAILURE;
            }
        };
        let Ok(data) = container::decode(&raw) else {
            eprintln!("{path}: not a font");
            return ExitCode::FAILURE;
        };
        let faces = sfnt::font_count(&data).unwrap_or(0);
        for i in 0..faces {
            match Font::parse(&data, i) {
                Ok(font) => out.push_str(&Entry::new(&font, &raw, i, source, class).line()),
                Err(e) => {
                    eprintln!("{path} face {i}: {e}");
                    return ExitCode::FAILURE;
                }
            }
        }
    }
    print!("{out}");
    ExitCode::SUCCESS
}
