use std::collections::HashMap;
use dovo_page::Wants;
use dovo_page::model::How;
use dovo_pdf::content::{ResourceCache, ResourceKey, page_model};
use dovo_pdf::{Document, Object};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let doc = Document::open(std::fs::read(&args[1]).unwrap(), "").unwrap();
    if args[2] == "find" { find(&doc, &args[3]); return; }
    if args[2] == "marks" { marks(&doc, args[3].parse::<usize>().unwrap() - 1); return; }
    if args[2] == "runs" { runs(&doc, args[3].parse::<usize>().unwrap() - 1); return; }
    let cache = ResourceCache::default();
    let mut none: HashMap<u32, (usize, usize, String)> = HashMap::new();
    for p in doc.pages().unwrap().iter().take(args.get(2).map_or(10000, |n| n.parse().unwrap())) {
        let m = page_model(&doc, &cache, p, Wants::TEXT);
        for r in &m.runs {
            for g in r.glyphs.start as usize..r.glyphs.end as usize {
                let e = none.entry(r.font).or_insert((0, 0, String::new()));
                e.1 += 1;
                if m.glyphs.how[g] == How::None {
                    e.0 += 1;
                    if e.2.len() < 40 { e.2.push_str(&format!("{} ", m.glyphs.id[g])); }
                }
            }
        }
    }

    problems(&doc);
    if args.len() > 4 { for n in args[4].split(",") { show(&doc, n.parse().unwrap()); } return; }
    if args.len() > 3 { fonts(&doc, args[3].parse().unwrap()); return; }
    let mut v: Vec<_> = none.into_iter().filter(|e| e.1.0 > 0).collect();
    v.sort_by_key(|e| std::cmp::Reverse(e.1.0));
    for (id, (n, total, gids)) in v.iter().take(8) {
        let desc = match cache.key(*id) {
            Some(ResourceKey::Object(r)) => {
                let o = doc.get(r).unwrap();
                let d = o.dict().unwrap().clone();
                let show = |k: &[u8]| d.get(k).map(|v| format!("{:?}", doc.resolve(v).map(|v| match v { Object::Stream(_) => "stream".to_string(), Object::Dict(d) => format!("dict{:?}", d.iter().map(|(k, _)| String::from_utf8_lossy(k.as_bytes()).into_owned()).collect::<Vec<_>>()), o => format!("{o:?}").chars().take(120).collect() }))).unwrap_or_default();
                let fd = d.get(b"FontDescriptor").and_then(|f| doc.resolve_dict(f).ok().flatten()).or_else(|| d.get_array(b"DescendantFonts").and_then(|a| doc.resolve_dict(&a[0]).ok().flatten()).and_then(|c| c.get(b"FontDescriptor").and_then(|f| doc.resolve_dict(f).ok().flatten())));
                let files: Vec<String> = fd.as_ref().map(|fd| fd.iter().filter(|(k, _)| k.as_bytes().starts_with(b"FontFile")).map(|(k, v)| { let sub = doc.resolve(v).ok().and_then(|s| s.as_stream().and_then(|s| s.dict.get_name(b"Subtype").map(|n| String::from_utf8_lossy(n).into_owned()))); format!("{}{:?}", String::from_utf8_lossy(k.as_bytes()), sub) }).collect()).unwrap_or_default();
                format!("{} {} enc={} tu={} flags={:?} files={:?}", show(b"Subtype"), show(b"BaseFont"), show(b"Encoding"), d.contains(b"ToUnicode"), fd.as_ref().and_then(|f| f.get_int(b"Flags")), files)
            }
            k => format!("{k:?}"),
        };
        println!("{n}/{total} gids {gids}\n    {desc}");
    }
}
#[allow(dead_code)]
fn problems(doc: &Document) {
    let cache = ResourceCache::default();
    let mut seen = HashMap::new();
    for p in doc.pages().unwrap().iter().take(40) {
        let t = dovo_pdf::content::page_text(doc, &cache, p);
        for pr in t.problems { *seen.entry(format!("{:?} {}", pr.kind, pr.detail)).or_insert(0) += 1; }
    }
    println!("{seen:?}");
}
#[allow(dead_code)]
fn fonts(doc: &Document, page: usize) {
    let p = &doc.pages().unwrap()[page];
    let f = p.resources.get(b"Font").and_then(|f| doc.resolve_dict(f).ok().flatten()).unwrap_or_default();
    for (k, v) in f.iter() {
        let d = doc.resolve_dict(v).ok().flatten().unwrap_or_default();
        let keys: Vec<String> = d.iter().map(|(k, v)| format!("{}={}", String::from_utf8_lossy(k.as_bytes()), format!("{v:?}").chars().take(60).collect::<String>())).collect();
        println!("{} -> {:?}: {}", String::from_utf8_lossy(k.as_bytes()), v.as_ref(), keys.join(" "));
    }
}
#[allow(dead_code)]
fn show(doc: &Document, n: u32) {
    let o = doc.get(dovo_pdf::Ref::new(n, 0));
    println!("{n}: {}", format!("{o:?}").chars().take(900).collect::<String>());
}
#[allow(dead_code)]
fn find(doc: &Document, needle: &str) {
    for n in doc.object_numbers() {
        let Ok(o) = doc.get(dovo_pdf::Ref::new(n, 0)) else { continue };
        let Some(d) = o.dict() else { continue };
        if d.get_name(b"BaseFont").is_some_and(|b| String::from_utf8_lossy(b).contains(needle)) {
            println!("{n}: {}", format!("{o:?}").chars().take(600).collect::<String>());
            if let Some(Ok(Object::Stream(s))) = d.get(b"ToUnicode").map(|t| doc.resolve(t)) {
                let data = doc.decode_stream(&s).map(|d| d.data).unwrap_or_default();
                println!("ToUnicode: {}", String::from_utf8_lossy(&data).chars().take(1500).collect::<String>());
            }
            return;
        }
    }
}
#[allow(dead_code)]
fn runs(doc: &Document, page: usize) {
    let cache = ResourceCache::default();
    let p = &doc.pages().unwrap()[page];
    let m = page_model(doc, &cache, p, Wants::ALL);
    fn walk(m: &dovo_page::Page, list: u32, depth: usize) {
        for it in m.list(list) {
            match it.kind {
                dovo_page::model::ItemKind::Text => {
                    let r = &m.runs[it.index as usize];
                    let t: String = (r.glyphs.start..r.glyphs.end).map(|g| m.glyph_text(g as usize)).collect();
                    let st = &m.states[it.state as usize];
                    println!("{}text {:?} font {} size {} render {:?} m {:?} fill {:?} alpha {} {:?}", "  ".repeat(depth), t, r.font, r.size, r.render, (r.matrix.e as i32, r.matrix.f as i32), st.fill, st.fill_alpha, &m.values[st.fill.components.start as usize..st.fill.components.end as usize]);
                }
                dovo_page::model::ItemKind::Place => {
                    let pl = &m.placed[it.index as usize];
                    println!("{}place {:?} obj {} bbox {:?}", "  ".repeat(depth), pl.kind, pl.object, pl.bbox);
                    walk(m, pl.list, depth + 1);
                }
                k => println!("{}{:?}", "  ".repeat(depth), k),
            }
        }
    }
    walk(&m, m.main, 0);
}
#[allow(dead_code)]
fn marks(doc: &Document, page: usize) {
    let cache = ResourceCache::default();
    let p = &doc.pages().unwrap()[page];
    let m = page_model(doc, &cache, p, Wants::ALL);
    for mk in &m.marks {
        let items = &m.list(mk.list)[mk.items.start as usize..mk.items.end as usize];
        let t: String = items.iter().filter(|i| i.kind == dovo_page::model::ItemKind::Text).map(|i| { let r = &m.runs[i.index as usize]; (r.glyphs.start..r.glyphs.end).map(|g| m.glyph_text(g as usize)).collect::<String>() }).collect();
        println!("{} mcid {:?} alt? parent {:?} text {:?}", mk.tag, mk.mcid, mk.parent, t.chars().take(60).collect::<String>());
    }
}
