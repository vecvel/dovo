//! Corpus checks for the PDF object layer.
//!
//!   pdfcheck scan <dir> <passwords.tsv|-> <out-dir> [--keep]
//!       Every PDF under <dir>: open (with its password when listed), read every object and
//!       decode every stream, then save incrementally (the original must be a prefix) and in full
//!       (plain; object streams; AES-256), read each back and compare the document model (pages,
//!       boxes, rotation, each page's object graph). Writes <out-dir>/ours.tsv (one line per file:
//!       path, status, pages and per-page boxes, as the PDFKit oracle prints them) and
//!       <out-dir>/oracle-in.tsv (`key, file, password` for every original and, with --keep,
//!       every written file keyed `<original>#<kind>`), the PDFKit oracle's input.
//!   pdfcheck time <file> [password]
//!       Opens the file, walks every page and reads every object: times for each step (on a
//!       thread with a 512 KB stack, as an iPhone app's secondary threads have).
//!   pdfcheck bench <open|first|walk|all|save|text> <file> [password]
//!       One stage, timed, for comparing with other readers process by process (peak memory
//!       from `/usr/bin/time -l`): `open` opens the file (memory-mapped, as the platform layer
//!       passes it), `first` also reads the first page's boxes; `walk` every page's; `all` also reads every
//!       object; `save` walks and writes the whole document anew; `text` reads every page's
//!       text. Prints `stage file ms pages`.
//!   pdfcheck text <dir> <passwords.tsv|-> <out-dir> [skip-dir-name]
//!       Every PDF under <dir> (but folders named skip-dir-name): every page's text, as the
//!       page's glyphs in paint order. Writes <out-dir>/ours/<n>.txt (pages separated by a form
//!       feed), <out-dir>/ours/<n>.nofig.txt (the same without text in marked content tagged
//!       Figure, which PDFKit leaves out), <out-dir>/ours-text.tsv (`n, status, pages, ms, glyphs, how counts, problems`,
//!       ms for opening and reading every page's text) and <out-dir>/oracle-in.tsv
//!       (`n, file, password`, the PDFKit oracle's `text` input).
//!   pdfcheck compare <ours.tsv> <pdfkit.tsv>
//!       Page counts, boxes (to 0.01 pt) and rotation against the oracle's; a written file is
//!       compared with what we read from its original (the incremental one has page 1 turned
//!       90 degrees more).

use std::collections::HashMap;
use std::io::Write;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use dovo_page::model::{Problem, SourceStream};
use dovo_page::sink::{GroupEdge, MarkedEdge, TextRunRef};
use dovo_page::{How, Sink, TextSink, Wants};
use dovo_pdf::content::{ResourceCache, page_text, read_page};
use dovo_pdf::crypt::Permissions;
use dovo_pdf::{Document, Encryption, Error, Object, Ref, WriteOptions};

fn pdfs(dir: &Path, skip: &str, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
    entries.sort();
    for p in entries {
        if p.is_dir() {
            if p.file_name().is_none_or(|n| n != skip) {
                pdfs(&p, skip, out);
            }
        } else if p.extension().is_some_and(|e| e.eq_ignore_ascii_case("pdf")) {
            out.push(p);
        }
    }
}

/// Page lines as the oracle prints them: `count` then `x0,y0,x1,y1;cx0,cy0,cx1,cy1;rot` a page.
fn model_line(doc: &Document) -> Result<String, Error> {
    let pages = doc.pages()?;
    let mut s = pages.len().to_string();
    for p in &pages {
        let m = p.media_box;
        let c = p.crop_box;
        s.push_str(&format!(
            "\t{:.2},{:.2},{:.2},{:.2};{:.2},{:.2},{:.2},{:.2};{}",
            m.x0, m.y0, m.x1, m.y1, c.x0, c.y0, c.x1, c.y1, p.rotate
        ));
    }
    Ok(s)
}

/// Whether two objects are the same graph (references matched up as they're met), walked with a
/// work list so long chains (outlines, annotation links) don't deepen the stack.
fn same(a: &Document, oa: &Object, b: &Document, ob: &Object, map: &mut HashMap<u32, u32>, budget: &mut usize) -> Result<(), String> {
    // (object here, object there, the object number here that holds them)
    let mut work = vec![(oa.clone(), ob.clone(), 0)];
    while let Some((oa, ob, at)) = work.pop() {
        if *budget == 0 {
            return Ok(());
        }
        *budget -= 1;
        let ok = match (&oa, &ob) {
            (Object::Ref(ra), Object::Ref(rb)) => {
                if let Some(&m) = map.get(&ra.num) {
                    m == rb.num
                } else {
                    map.insert(ra.num, rb.num);
                    match (a.get(*ra), b.get(*rb)) {
                        (Ok(x), Ok(y)) => {
                            work.push(((*x).clone(), (*y).clone(), ra.num));
                            true
                        }
                        // Damage carried over unchanged (an incremental update), or written as null.
                        (Err(_), Err(_)) => true,
                        (Err(_), Ok(y)) => y.is_null(),
                        (Ok(_), Err(_)) => false,
                    }
                }
            }
            // A reference to a missing or unreadable object is written as null.
            (Object::Ref(r), Object::Null) => a.get(*r).map_or(true, |o| o.is_null()),
            (Object::Array(x), Object::Array(y)) => {
                work.extend(x.iter().cloned().zip(y.iter().cloned()).map(|(p, q)| (p, q, at)).rev());
                x.len() == y.len()
            }
            (Object::Stream(x), Object::Dict(y)) if y.has_type(b"Page") => {
                // A page read as a stream is written as a dictionary, its data its contents
                // when it had none.
                let mut x = streams_only(a, &x.dict);
                for key in [&b"Length"[..], b"Filter", b"DecodeParms"] {
                    x.remove(key);
                }
                let mut y = streams_only(b, y);
                if !x.contains(b"Contents") {
                    y.remove(b"Contents");
                }
                same_dict(&x, &y, &[], at, &mut work)
            }
            (Object::Dict(x), Object::Dict(y)) if y.has_type(b"Page") => {
                // A page's `/Contents` compared by its streams (the writers may leave out the rest).
                let (x, y) = (streams_only(a, x), streams_only(b, y));
                same_dict(&x, &y, &[], at, &mut work)
            }
            (Object::Dict(x), Object::Dict(y)) => same_dict(x, y, &[], at, &mut work),
            (Object::Stream(x), Object::Stream(y)) => {
                same_dict(&x.dict, &y.dict, &[b"Filter", b"DecodeParms"], at, &mut work)
                    && match (a.decode_stream(x), b.decode_stream(y)) {
                        (Ok(p), Ok(q)) => p.data == q.data,
                        (Err(_), Err(_)) => x.data == y.data,
                        _ => false,
                    }
            }
            (Object::Real(x), Object::Real(y)) => x == y || (x - y).abs() < 1e-9,
            (x, y) => x == y,
        };
        if !ok {
            let short = |o: &Object| {
                let mut v = Vec::new();
                dovo_pdf::write::push_object(&mut v, o);
                String::from_utf8_lossy(&v[..v.len().min(120)]).into_owned()
            };
            return Err(format!("in object {at}: {} / {}", short(&oa), short(&ob)));
        }
    }
    Ok(())
}

/// Page `d` with only the streams in its `/Contents` (the key gone when none is).
fn streams_only(doc: &Document, d: &dovo_pdf::Dict) -> dovo_pdf::Dict {
    let mut d = d.clone();
    let Some(c) = d.get(b"Contents").cloned() else { return d };
    let is_stream = |o: &Object| matches!(o, Object::Ref(r) if doc.get(*r).is_ok_and(|o| matches!(*o, Object::Stream(_))));
    match doc.resolve(&c) {
        Ok(Object::Stream(_)) => {}
        Ok(Object::Array(items)) if items.iter().all(is_stream) => {}
        Ok(Object::Array(items)) if items.iter().any(is_stream) => {
            d.set(b"Contents", Object::Array(items.into_iter().filter(is_stream).collect()));
        }
        _ => {
            d.remove(b"Contents");
        }
    }
    d
}

/// Dictionaries with the same keys apart from `/Length`, `/Parent`, the `/Type` of a page or tree
/// node and a catalog's `/Pages` (the tree is compared through the pages, and the writers rebuild
/// or correct one that says otherwise than was read) and `skip`; their values go on the work list.
fn same_dict(x: &dovo_pdf::Dict, y: &dovo_pdf::Dict, skip: &[&[u8]], at: u32, work: &mut Vec<(Object, Object, u32)>) -> bool {
    let catalog = x.has_type(b"Catalog");
    let tree = y.has_type(b"Page") || y.has_type(b"Pages");
    let counted =
        |k: &[u8]| !matches!(k, b"Length" | b"Parent") && !(catalog && k == b"Pages") && !(tree && k == b"Type") && !skip.contains(&k);
    let keys = |d: &dovo_pdf::Dict| d.iter().filter(|(k, _)| counted(k.as_bytes())).count();
    if keys(x) != keys(y) {
        return false;
    }
    for (k, v) in x.iter().filter(|(k, _)| counted(k.as_bytes())) {
        match y.get(k.as_bytes()) {
            Some(w) => work.push((v.clone(), w.clone(), at)),
            None => return false,
        }
    }
    true
}

/// The models of two documents agree: page count, boxes, rotation, and each page's graph.
fn same_model(a: &Document, b: &Document) -> Result<(), String> {
    let (la, lb) = (model_line(a).map_err(|e| e.to_string())?, model_line(b).map_err(|e| e.to_string())?);
    if la != lb {
        let first = la.split('\t').zip(lb.split('\t')).find(|(x, y)| x != y).map(|(x, y)| format!(" ({x} / {y})")).unwrap_or_default();
        return Err(format!("pages differ: {} vs {}{first}", la.split('\t').next().unwrap_or(""), lb.split('\t').next().unwrap_or("")));
    }
    let (pa, pb) = (a.page_ids().map_err(|e| e.to_string())?, b.page_ids().map_err(|e| e.to_string())?);
    let mut map = HashMap::new();
    let mut budget = 2_000_000;
    for (i, (x, y)) in pa.iter().zip(&pb).enumerate() {
        same(a, &Object::Ref(*x), b, &Object::Ref(*y), &mut map, &mut budget).map_err(|e| format!("page {i} graph differs: {e}"))?;
    }
    Ok(())
}

struct Outcome {
    line: String,
    outputs: Vec<(String, String, String)>,
}

fn check(path: &Path, password: &str, out_dir: &Path, tag: &str) -> Outcome {
    let name = path.display().to_string();
    let fail = |status: String| Outcome { line: format!("{name}\t{status}"), outputs: Vec::new() };
    let data = match std::fs::read(path) {
        Ok(d) => d,
        Err(e) => return fail(format!("io {e}")),
    };
    let t = Instant::now();
    let doc = match Document::open(data.clone(), password) {
        Ok(d) => d,
        Err(e) => return fail(format!("open-error {e}")),
    };
    let open_ms = t.elapsed().as_secs_f64() * 1e3;
    // A wrong password must not open an encrypted file that needs one.
    let mut notes = Vec::new();
    if doc.security().is_some() {
        let s = doc.security().unwrap();
        notes.push(format!("R{}{}", s.revision, if s.owner { "o" } else { "u" }));
        if !password.is_empty() && Document::open(data.clone(), "wrong-password-xyz").is_ok() && Document::open(data.clone(), "").is_err() {
            notes.push("WRONG-PASSWORD-OPENED".into());
        }
    }
    if doc.repaired() {
        notes.push("repaired".into());
    }
    let model = match model_line(&doc) {
        Ok(m) => m,
        Err(e) => return fail(format!("pages-error {e}")),
    };
    // Every object and every stream.
    let mut bad_objects = 0;
    let mut bad_streams = 0;
    for n in doc.object_numbers() {
        match doc.get(Ref::new(n, 0)) {
            Ok(o) => {
                if let Object::Stream(s) = &*o
                    && let Err(e) = doc.decode_stream(s)
                    && !matches!(e, Error::Unsupported(_))
                {
                    bad_streams += 1;
                }
            }
            Err(_) => bad_objects += 1,
        }
    }
    if bad_objects > 0 {
        notes.push(format!("bad-objects={bad_objects}"));
    }
    if bad_streams > 0 {
        notes.push(format!("bad-streams={bad_streams}"));
    }
    let mut outputs = Vec::new();
    // Every check that fails, in order; "ok" when none does.
    let mut failed: Vec<String> = Vec::new();
    // Incremental: an edit on the first page, the original a prefix, the same model after.
    let mut edited = doc.clone();
    let edit = edited.page_count().ok().filter(|&n| n > 0).map(|_| edited.rotate_page(0, 90));
    match edited.save_incremental() {
        Ok(out) => {
            if !out.starts_with(&data) {
                failed.push("INCREMENTAL-NOT-PREFIX".into());
            }
            match Document::open(out.clone(), password) {
                Ok(back) => {
                    let mut expect = doc.clone();
                    if edit.is_some() {
                        let _ = expect.rotate_page(0, 90);
                    }
                    if let Err(e) = same_model(&expect, &back) {
                        failed.push(format!("INCREMENTAL-MODEL {e}"));
                    }
                }
                Err(e) => failed.push(format!("INCREMENTAL-REOPEN {e}")),
            }
            let p = out_dir.join(format!("{tag}-inc.pdf"));
            let _ = std::fs::write(&p, &out);
            outputs.push((name.clone(), "inc".into(), p.display().to_string()));
        }
        Err(e) => failed.push(format!("INCREMENTAL-ERROR {e}")),
    }
    // Full rewrites.
    let variants = [
        ("full", WriteOptions::default()),
        ("objstm", WriteOptions { object_streams: true, compress: true, ..WriteOptions::default() }),
        (
            "aes",
            WriteOptions {
                encryption: Encryption::Aes256 {
                    user: "user".into(),
                    owner: "owner".into(),
                    permissions: Permissions::ALL,
                    encrypt_metadata: true,
                },
                seed: b"corpus".to_vec(),
                ..WriteOptions::default()
            },
        ),
    ];
    for (kind, opts) in variants {
        match doc.save_full(&opts) {
            Ok(out) => {
                let pw = if kind == "aes" { "user" } else { "" };
                match Document::open(out.clone(), pw) {
                    Ok(back) => {
                        if back.repaired() {
                            failed.push(format!("FULL-{kind}-REPAIRED"));
                        } else if let Err(e) = same_model(&doc, &back) {
                            failed.push(format!("FULL-{kind}-MODEL {e}"));
                        }
                    }
                    Err(e) => failed.push(format!("FULL-{kind}-REOPEN {e}")),
                }
                if kind != "objstm" {
                    let p = out_dir.join(format!("{tag}-{kind}.pdf"));
                    let _ = std::fs::write(&p, &out);
                    outputs.push((name.clone(), kind.into(), p.display().to_string()));
                }
            }
            Err(e) => failed.push(format!("FULL-{kind}-ERROR {e}")),
        }
    }
    let status = if failed.is_empty() { "ok".to_string() } else { failed.join("; ") };
    Outcome { line: format!("{name}\t{status}\t{open_ms:.2}\t{}\t{model}", notes.join(",")), outputs }
}

/// A file's identity, the same for every hard link to it (the corpus links encrypted files into
/// a folder of their own).
fn file_id(p: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::metadata(p).ok().map(|m| (m.dev(), m.ino()))
}

fn passwords(path: &str) -> HashMap<(u64, u64), String> {
    let mut m = HashMap::new();
    if path == "-" {
        return m;
    }
    let root = Path::new(path).parent().unwrap_or(Path::new("."));
    for line in std::fs::read_to_string(path).unwrap_or_default().lines().skip(1) {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() >= 3 {
            let pw = if !f[1].is_empty() { f[1] } else { f[2] };
            if let Some(id) = file_id(&root.join(f[0])) {
                m.insert(id, pw.to_string());
            }
        }
    }
    m
}

fn scan(dir: &str, pw_file: &str, out_dir: &str, keep: bool) {
    let mut files = Vec::new();
    pdfs(Path::new(dir), "", &mut files);
    let pws = passwords(pw_file);
    let out_dir = PathBuf::from(out_dir);
    std::fs::create_dir_all(out_dir.join("files")).unwrap();
    let mut ours = std::fs::File::create(out_dir.join("ours.tsv")).unwrap();
    let mut oracle_in = std::fs::File::create(out_dir.join("oracle-in.tsv")).unwrap();
    let mut counts: HashMap<String, usize> = HashMap::new();
    for (i, f) in files.iter().enumerate() {
        let pw = file_id(f).and_then(|id| pws.get(&id).cloned()).unwrap_or_default();
        let pw_shown = pw.clone();
        let (tx, rx) = mpsc::channel();
        let (f2, od) = (f.clone(), out_dir.join("files"));
        let tag = format!("{i:05}");
        std::thread::spawn(move || {
            let r = catch_unwind(AssertUnwindSafe(|| check(&f2, &pw, &od, &tag)));
            let _ = tx.send(r);
        });
        let outcome = match rx.recv_timeout(Duration::from_secs(60)) {
            Ok(Ok(o)) => o,
            Ok(Err(_)) => Outcome { line: format!("{}\tPANIC", f.display()), outputs: Vec::new() },
            Err(_) => Outcome { line: format!("{}\tTIMEOUT", f.display()), outputs: Vec::new() },
        };
        let status = outcome.line.split('\t').nth(1).unwrap_or("").split(' ').next().unwrap_or("").to_string();
        *counts.entry(status).or_default() += 1;
        writeln!(ours, "{}", outcome.line).unwrap();
        writeln!(oracle_in, "{}\t{}\t{pw_shown}", f.display(), f.display()).unwrap();
        if keep {
            for (orig, kind, p) in &outcome.outputs {
                let pw = if kind == "aes" { "user" } else { pw_shown.as_str() };
                writeln!(oracle_in, "{orig}#{kind}\t{p}\t{pw}").unwrap();
            }
        } else {
            for (_, _, p) in &outcome.outputs {
                let _ = std::fs::remove_file(p);
            }
        }
    }
    let mut c: Vec<_> = counts.into_iter().collect();
    c.sort();
    println!("{} files", files.len());
    for (k, v) in c {
        println!("{v:6}  {k}");
    }
}

/// A file mapped read-only into memory.
struct Mapped {
    ptr: *mut u8,
    len: usize,
}

// SAFETY: the mapping is read-only and lives until drop.
unsafe impl Send for Mapped {}
unsafe impl Sync for Mapped {}

unsafe extern "C" {
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
}

impl Mapped {
    fn open(path: &str) -> std::io::Result<Mapped> {
        use std::os::fd::AsRawFd;
        let f = std::fs::File::open(path)?;
        let len = f.metadata()?.len() as usize;
        if len == 0 {
            return Ok(Mapped { ptr: std::ptr::null_mut(), len: 0 });
        }
        const PROT_READ: i32 = 1;
        const MAP_PRIVATE: i32 = 2;
        // SAFETY: a fresh read-only private mapping of the whole open file.
        let ptr = unsafe { mmap(std::ptr::null_mut(), len, PROT_READ, MAP_PRIVATE, f.as_raw_fd(), 0) };
        if ptr as isize == -1 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(Mapped { ptr, len })
    }
}

impl AsRef<[u8]> for Mapped {
    fn as_ref(&self) -> &[u8] {
        if self.len == 0 {
            return &[];
        }
        // SAFETY: ptr..ptr+len is mapped readable for the value's life.
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }
}

impl Drop for Mapped {
    fn drop(&mut self) {
        if self.len > 0 {
            // SAFETY: unmapping what open mapped.
            unsafe { munmap(self.ptr, self.len) };
        }
    }
}

fn bench(stage: &str, file: &str, password: &str) {
    let t = Instant::now();
    let doc = Document::open(Mapped::open(file).unwrap(), password).unwrap();
    if stage == "open" {
        std::hint::black_box(doc.trailer());
    } else if stage == "first" {
        std::hint::black_box(doc.page(0).unwrap().media_box);
    } else {
        std::hint::black_box(doc.pages().unwrap().len());
        if stage == "all" {
            for n in doc.object_numbers() {
                let _ = std::hint::black_box(doc.get(Ref::new(n, 0)));
            }
        }
        if stage == "save" {
            std::hint::black_box(doc.save_full(&WriteOptions::default()).unwrap());
        }
        if stage == "text" {
            let cache = ResourceCache::default();
            for p in doc.pages().unwrap() {
                std::hint::black_box(page_text(&doc, &cache, &p).text.len());
            }
        }
    }
    let ms = t.elapsed().as_secs_f64() * 1e3;
    // The page count only where the stage walked the tree anyway (peak memory is the stage's).
    let count = if matches!(stage, "open" | "first") { "-".to_string() } else { doc.page_count().unwrap().to_string() };
    println!("{stage}\t{file}\t{ms:.2}\t{count}");
}

/// This process's resident memory now, in MB (from `ps`).
fn rss_mb() -> f64 {
    let out = std::process::Command::new("ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output();
    out.ok().and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<f64>().ok()).unwrap_or(0.0) / 1024.0
}

fn time(file: &str, password: &str) {
    let data = std::fs::read(file).unwrap();
    let base = rss_mb();
    let mut steps = Vec::new();
    let mut step =
        |name: &str, t: Instant| steps.push(format!("{name} {:.1} ms ({:.0} MB)", t.elapsed().as_secs_f64() * 1e3, rss_mb() - base));
    let t = Instant::now();
    let doc = Document::open(data, password).unwrap();
    step("open", t);
    let t = Instant::now();
    let pages = doc.pages().unwrap();
    step("pages", t);
    let t = Instant::now();
    let n = doc.object_numbers().into_iter().filter(|&num| doc.get(Ref::new(num, 0)).is_ok()).count();
    step("every object", t);
    let t = Instant::now();
    let mut d = doc.clone();
    d.rotate_page(0, 90).unwrap();
    let inc = d.save_incremental().unwrap();
    step(&format!("incremental save (+{} bytes)", inc.len() - doc.original().unwrap().len()), t);
    drop(inc);
    let t = Instant::now();
    let full = doc.save_full(&WriteOptions { object_streams: true, compress: true, ..WriteOptions::default() }).unwrap();
    step(&format!("full save ({} bytes)", full.len()), t);
    println!("{file}: {} pages, {n} objects; memory over the file's bytes after each step\n  {}", pages.len(), steps.join("\n  "));
}

fn compare(ours: &str, theirs: &str) {
    let load = |p: &str| -> Vec<Vec<String>> {
        std::fs::read_to_string(p).unwrap().lines().map(|l| l.split('\t').map(str::to_string).collect()).collect()
    };
    let a: HashMap<String, Vec<String>> = load(ours).into_iter().map(|f| (f[0].clone(), f)).collect();
    let (mut same_count, mut same_pages, mut both, mut diffs) = (0, 0, 0, Vec::new());
    for y in load(theirs) {
        let key = &y[0];
        let (path, kind) = key.split_once('#').unwrap_or((key, ""));
        let Some(x) = a.get(path) else { continue };
        let status = |f: &[String]| f.get(1).cloned().unwrap_or_default();
        // ours: path status ms notes count pages...; theirs: key status count pages...
        if status(x) != "ok" || status(&y) != "ok" {
            // A file we read but the oracle can't is noted; written files must always open.
            if status(x) == "ok" || !kind.is_empty() {
                diffs.push(format!("{key}: ours {} / oracle {}", status(x), status(&y)));
            }
            continue;
        }
        both += 1;
        let mut xs = x[4..].to_vec();
        if kind == "inc"
            && let Some(first) = xs.get_mut(1)
            && let Some((boxes, rot)) = first.rsplit_once(';')
        {
            *first = format!("{boxes};{}", (rot.parse::<u32>().unwrap_or(0) + 90) % 360);
        }
        let ys = &y[2..];
        if xs.first().map(String::as_str) == ys.first().map(String::as_str) {
            same_count += 1;
        }
        let close = xs.len() == ys.len()
            && xs.iter().zip(ys).skip(1).all(|(p, q)| {
                let parse = |s: &str| s.split([',', ';']).map(|v| v.parse::<f64>().unwrap_or(f64::NAN)).collect::<Vec<_>>();
                let (u, v) = (parse(p), parse(q));
                u.len() == v.len() && u.iter().zip(&v).all(|(m, n)| (m - n).abs() <= 0.011)
            });
        if close {
            same_pages += 1;
        } else {
            let first_diff = xs
                .iter()
                .zip(ys)
                .skip(1)
                .position(|(p, q)| p != q)
                .map(|i| format!(" (page {}: {} / {})", i + 1, xs[i + 1], ys[i + 1]))
                .unwrap_or_default();
            diffs.push(format!(
                "{key}: ours {} pages / oracle {}{first_diff}",
                xs.first().cloned().unwrap_or_default(),
                ys.first().cloned().unwrap_or_default()
            ));
        }
    }
    println!("{both} files both read; page count equal {same_count}; every page's boxes and rotation equal {same_pages}");
    diffs.sort();
    for d in diffs {
        println!("  {d}");
    }
}

/// A page's text without what marked content tagged Figure holds.
struct NoFigures {
    inner: TextSink,
    open: Vec<bool>,
}

impl Sink for NoFigures {
    fn wants(&self) -> Wants {
        Wants::TEXT | Wants::STRUCTURE
    }

    fn stream(&mut self, s: SourceStream) -> u32 {
        self.inner.stream(s)
    }

    fn text(&mut self, run: &TextRunRef<'_>) {
        if !self.open.contains(&true) {
            self.inner.text(run);
        }
    }

    fn group(&mut self, edge: GroupEdge<'_>) {
        self.inner.group(edge);
    }

    fn marked(&mut self, edge: MarkedEdge<'_>) {
        match edge {
            MarkedEdge::Begin { tag, .. } => self.open.push(tag == b"Figure"),
            MarkedEdge::End => {
                self.open.pop();
            }
        }
    }

    fn problem(&mut self, _: Problem) {}
}

/// One file's text: the status line, the pages' text, the pages' text without figures, and the
/// text replacement text (ActualText) gave on each page.
fn file_text(path: &Path, password: &str) -> [String; 4] {
    let t = Instant::now();
    let failed = |e: String| [e, String::new(), String::new(), String::new()];
    let doc = match Document::open(std::fs::read(path).unwrap_or_default(), password) {
        Ok(d) => d,
        Err(e) => return failed(format!("open-error {e}")),
    };
    let pages = match doc.pages() {
        Ok(p) => p,
        Err(e) => return failed(format!("pages-error {e}")),
    };
    let cache = ResourceCache::default();
    let texts: Vec<_> = pages.iter().map(|p| page_text(&doc, &cache, p)).collect();
    let ms = t.elapsed().as_secs_f64() * 1e3;
    let (mut out, mut alt, mut glyphs, mut problems) = (Vec::new(), Vec::new(), 0, 0);
    let mut how: HashMap<String, usize> = HashMap::new();
    for t in &texts {
        out.push(t.text.as_str());
        alt.push(t.glyphs.iter().filter(|g| g.how == How::ActualText).map(|g| t.glyph_text(g)).collect::<String>());
        glyphs += t.glyphs.len();
        problems += t.problems.len();
        for g in &t.glyphs {
            *how.entry(format!("{:?}", g.how)).or_default() += 1;
        }
    }
    let mut how: Vec<String> = how.into_iter().map(|(k, v)| format!("{k}={v}")).collect();
    how.sort();
    let mut no_figures = Vec::new();
    for p in &pages {
        let c = p.crop_box;
        let mut sink = NoFigures { inner: TextSink::visible_in([c.x0, c.y0, c.x1, c.y1].map(|v| v as f32)), open: Vec::new() };
        read_page(&doc, &cache, p, &mut sink);
        no_figures.push(sink.inner.finish().text);
    }
    [format!("ok\t{}\t{ms:.2}\t{glyphs}\t{}\t{problems}", pages.len(), how.join(",")), out.join("\x0c"), no_figures.join("\x0c"), alt.join("\x0c")]
}

fn text(dir: &str, pw_file: &str, out_dir: &str, skip: &str) {
    let mut files = Vec::new();
    pdfs(Path::new(dir), skip, &mut files);
    let pws = passwords(pw_file);
    let out_dir = PathBuf::from(out_dir);
    std::fs::create_dir_all(out_dir.join("ours")).unwrap();
    let mut tsv = std::fs::File::create(out_dir.join("ours-text.tsv")).unwrap();
    let mut oracle_in = std::fs::File::create(out_dir.join("oracle-in.tsv")).unwrap();
    for (i, f) in files.iter().enumerate() {
        let pw = file_id(f).and_then(|id| pws.get(&id).cloned()).unwrap_or_default();
        writeln!(oracle_in, "{i}\t{}\t{pw}", f.display()).unwrap();
        let (tx, rx) = mpsc::channel();
        let f2 = f.clone();
        // On a thread with the stack an iPhone app's secondary threads get (512 KB).
        std::thread::Builder::new()
            .stack_size(512 << 10)
            .spawn(move || {
                let _ = tx.send(catch_unwind(AssertUnwindSafe(|| file_text(&f2, &pw))));
            })
            .unwrap();
        let [status, body, no_figures, alt] = match rx.recv_timeout(Duration::from_secs(120)) {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => ["PANIC".to_string(), String::new(), String::new(), String::new()],
            Err(_) => ["TIMEOUT".to_string(), String::new(), String::new(), String::new()],
        };
        std::fs::write(out_dir.join("ours").join(format!("{i}.txt")), body).unwrap();
        std::fs::write(out_dir.join("ours").join(format!("{i}.nofig.txt")), no_figures).unwrap();
        std::fs::write(out_dir.join("ours").join(format!("{i}.alt.txt")), alt).unwrap();
        writeln!(tsv, "{i}\t{status}").unwrap();
    }
    println!("{} files", files.len());
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("scan") if args.len() >= 5 => scan(&args[2], &args[3], &args[4], args.get(5).is_some_and(|a| a == "--keep")),
        // On a thread with the stack an iPhone app's secondary threads get (512 KB).
        Some("time") if args.len() >= 3 => {
            let (file, pw) = (args[2].clone(), args.get(3).cloned().unwrap_or_default());
            std::thread::Builder::new().stack_size(512 << 10).spawn(move || time(&file, &pw)).unwrap().join().unwrap();
        }
        Some("bench") if args.len() >= 4 => bench(&args[2], &args[3], args.get(4).map_or("", String::as_str)),
        Some("compare") if args.len() >= 4 => compare(&args[2], &args[3]),
        Some("text") if args.len() >= 5 => text(&args[2], &args[3], &args[4], args.get(5).map_or("", String::as_str)),
        _ => eprintln!(
            "usage: pdfcheck scan <dir> <passwords.tsv|-> <out-dir> [--keep] | time <file> [password] | bench <open|first|walk|all|save|text> <file> [password] | compare <ours.tsv> <oracle.tsv> | text <dir> <passwords.tsv|-> <out-dir> [skip-dir-name]"
        ),
    }
}
