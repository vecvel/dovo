use super::*;
use crate::compose::Path;
use crate::formats::Decoded;
use crate::metadata::Metadata;
use crate::recipe::TextAlign;
use dovo_base::pixels::PictureRef;

const W: usize = 200;
const H: usize = 100;

fn rgba(f: impl Fn(usize, usize) -> [u8; 3]) -> Picture {
    let mut v = Vec::with_capacity(W * H * 4);
    for y in 0..H {
        for x in 0..W {
            let c = f(x, y);
            v.extend_from_slice(&[c[0], c[1], c[2], 255]);
        }
    }
    Picture::from_u8(W, H, PixelFormat::new(Layout::Rgba, 8), v).unwrap()
}

fn mask(f: impl Fn(usize, usize) -> u8) -> Vec<u8> {
    (0..W * H).map(|i| f(i % W, i / W)).collect()
}

fn bytes(p: &Picture) -> Vec<u8> {
    (0..p.height).flat_map(|y| p.plane_u8(0).unwrap().row(y)[..p.width].to_vec()).collect()
}

/// A platform whose subject, things and text are given.
struct Given {
    subject: Vec<u8>,
    things: Option<Vec<Vec<u8>>>,
    text: Option<Vec<u8>>,
}

fn gray(v: &[u8]) -> Picture {
    Picture::from_u8(W, H, PixelFormat::new(Layout::Gray, 8), v.to_vec()).unwrap()
}

impl Platform for Given {
    fn decode(&self, _: &[u8], _: usize) -> Result<Decoded, Error> {
        Err(Error::Unsupported("format"))
    }
    fn encode_heic(&self, _: &PictureRef<'_>, _: &Metadata, _: u8) -> Result<Vec<u8>, Error> {
        Err(Error::Unsupported("HEIC"))
    }
    fn subject_matte(&self, _: &PictureRef<'_>) -> Result<Picture, Error> {
        Ok(gray(&self.subject))
    }
    fn subject_things(&self, _: &PictureRef<'_>) -> Result<Vec<Picture>, Error> {
        let things = self.things.as_ref().ok_or(Error::Unsupported("things"))?;
        Ok(std::iter::once(&self.subject).chain(things).map(|m| gray(m)).collect())
    }
    fn text_regions(&self, _: &PictureRef<'_>) -> Result<Picture, Error> {
        self.text.as_ref().map(|t| gray(t)).ok_or(Error::Unsupported("text"))
    }
    fn text_path(&self, _: &str, _: &str, _: f64, _: f64, _: TextAlign) -> Result<Path, Error> {
        Err(Error::Unsupported("text"))
    }
}

/// Red on the left of x = 120, blue right of it.
fn two_colours() -> Picture {
    rgba(|x, _| if x < 120 { [200, 40, 30] } else { [30, 60, 200] })
}

#[test]
fn a_soft_edge_snaps_onto_the_pictures_edge_and_the_rest_stays() {
    // Red left of x = 400, blue right of it; the matte's edge is soft and two pixels off:
    // a ramp over x = 396..406.
    let (w, h) = (800usize, 60usize);
    let px: Vec<u8> = (0..w * h).flat_map(|i| if i % w < 400 { [200, 40, 30, 255] } else { [30, 60, 200, 255] }).collect();
    let mut m: Vec<u8> = (0..w * h).map(|i| (((406.0 - (i % w) as f32) / 10.0).clamp(0.0, 1.0) * 255.0) as u8).collect();
    let before = m.clone();
    refine(&px, w, h, &mut m);
    let at = |v: &[u8], x: usize| v[30 * w + x];
    for x in 390..410 {
        assert_eq!(at(&m, x), if x < 400 { 255 } else { 0 }, "x = {x}");
    }
    // Far from the edge, untouched.
    assert_eq!(at(&m, 100), at(&before, 100));
    assert_eq!(at(&m, 700), at(&before, 700));
}

#[test]
fn strands_in_the_unsure_band_follow_the_picture() {
    // Dark strands (hair) one pixel wide every third column over light background, in a band the
    // matte only knows as half in.
    let (w, h) = (1200usize, 40usize);
    let strand = |x: usize| (200..212).contains(&x) && x.is_multiple_of(3);
    let px: Vec<u8> = (0..w * h)
        .flat_map(|i| {
            let x = i % w;
            if x < 200 || strand(x) { [60, 40, 30, 255] } else { [225, 230, 235, 255] }
        })
        .collect();
    let mut m: Vec<u8> = (0..w * h).map(|i| match i % w { x if x < 200 => 255, x if x < 212 => 128, _ => 0 }).collect();
    refine(&px, w, h, &mut m);
    for x in 200..212 {
        let v = m[20 * w + x];
        if strand(x) { assert!(v > 230, "strand at {x}: {v}") } else { assert!(v < 25, "gap at {x}: {v}") }
    }
}

#[test]
fn an_edge_between_close_colours_is_left_as_it_was() {
    // Nearly the same white on both sides: the colour can't say where the edge is.
    let (w, h) = (800usize, 60usize);
    let px: Vec<u8> = (0..w * h)
        .flat_map(|i| {
            let (x, y) = (i % w, i / w);
            let n = ((x * 7 + y * 13) % 5) as u8;
            if x < 400 { [236 + n, 236 + n, 238, 255] } else { [234 + n, 237, 236 + n, 255] }
        })
        .collect();
    let mut m: Vec<u8> = (0..w * h).map(|i| (((410.0 - (i % w) as f32) / 16.0).clamp(0.0, 1.0) * 255.0) as u8).collect();
    let before = m.clone();
    refine(&px, w, h, &mut m);
    let most = m.iter().zip(&before).map(|(a, b)| a.abs_diff(*b)).max().unwrap();
    assert!(most <= 8, "moved by {most}");
}

#[test]
fn a_matte_all_in_or_all_out_is_left_alone() {
    let picture = two_colours();
    let px: Vec<u8> = (0..H).flat_map(|y| picture.plane_u8(0).unwrap().row(y)[..W * 4].to_vec()).collect();
    for v in [0u8, 255] {
        let mut m = vec![v; W * H];
        refine(&px, W, H, &mut m);
        assert!(m.iter().all(|&x| x == v));
    }
}

#[test]
fn box_means_match_a_plain_sum() {
    let (w, h, r) = (13, 7, 2);
    let src: Vec<f32> = (0..w * h).map(|i| ((i * 37) % 11) as f32).collect();
    let mut scratch = vec![0f32; w * h];
    let mut out = vec![0f32; w * h];
    box_mean(&src, w, h, r, &mut scratch, &mut out);
    for y in 0..h {
        for x in 0..w {
            let (mut sum, mut n) = (0f32, 0f32);
            for yy in y.saturating_sub(r)..=(y + r).min(h - 1) {
                for xx in x.saturating_sub(r)..=(x + r).min(w - 1) {
                    sum += src[yy * w + xx];
                    n += 1.0;
                }
            }
            assert!((out[y * w + x] - sum / n).abs() < 1e-4, "({x}, {y})");
        }
    }
}

#[test]
fn otsu_splits_two_groups() {
    let mut hist = [0u32; 256];
    hist[20] = 500;
    hist[30] = 300;
    hist[180] = 200;
    hist[200] = 100;
    let t = otsu(&hist);
    assert!((30..180).contains(&t), "{t}");
}

/// White paper with dark vertical strokes (two pixels on, two off) in `x0..x1`, `y0..y1`.
fn strokes(x: usize, y: usize, spans: &[(usize, usize, usize, usize)]) -> [u8; 3] {
    for &(x0, x1, y0, y1) in spans {
        if (x0..x1).contains(&x) && (y0..y1).contains(&y) && (x - x0) % 4 < 2 {
            return [20, 20, 30];
        }
    }
    [245, 243, 240]
}

const NEAR: (usize, usize, usize, usize) = (70, 100, 40, 60);
const FAR: (usize, usize, usize, usize) = (160, 192, 40, 60);

fn regions() -> Vec<u8> {
    mask(|x, y| if [NEAR, FAR].iter().any(|&(x0, x1, y0, y1)| (x0 - 2..x1 + 2).contains(&x) && (y0 - 2..y1 + 2).contains(&y)) { 255 } else { 0 })
}

#[test]
fn text_near_the_subject_is_kept_and_text_far_away_is_not() {
    let picture = rgba(|x, y| strokes(x, y, &[NEAR, FAR]));
    let subject = mask(|x, y| if (20..60).contains(&x) && (30..70).contains(&y) { 255 } else { 0 });
    let platform = Given { subject: subject.clone(), things: None, text: Some(regions()) };

    let without = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(without[50 * W + 72], 0);

    let m = bytes(&matte(&platform, &picture, true).unwrap());
    // A stroke of the near line is kept, the paper between strokes isn't.
    assert!(m[50 * W + 70] > 200 && m[50 * W + 71] > 200);
    assert!(m[50 * W + 73] < 50);
    // The far line stays out.
    assert!(m[50 * W + 160] < 50);
    // The subject is as it was.
    assert_eq!(m[50 * W + 40], 255);
}

#[test]
fn with_no_subject_all_text_is_kept() {
    let picture = rgba(|x, y| strokes(x, y, &[NEAR, FAR]));
    let platform = Given { subject: vec![0; W * H], things: None, text: Some(regions()) };
    let m = bytes(&matte(&platform, &picture, true).unwrap());
    assert!(m[50 * W + 70] > 200 && m[50 * W + 160] > 200);
}

#[test]
fn text_too_faint_to_read_is_left_out() {
    // Strokes barely darker than the paper.
    let picture = rgba(|x, y| if strokes(x, y, &[NEAR]) == [20, 20, 30] { [232, 230, 228] } else { [245, 243, 240] });
    let platform = Given { subject: vec![0; W * H], things: None, text: Some(regions()) };
    let m = bytes(&matte(&platform, &picture, true).unwrap());
    assert!(m.iter().all(|&v| v == 0));
}

#[test]
fn things_are_the_platforms_then_the_text_blocks() {
    let picture = rgba(|x, y| strokes(x, y, &[NEAR, FAR]));
    let left = mask(|x, y| if (20..40).contains(&x) && (30..70).contains(&y) { 255 } else { 0 });
    let right = mask(|x, y| if (40..60).contains(&x) && (30..70).contains(&y) { 255 } else { 0 });
    let subject: Vec<u8> = left.iter().zip(&right).map(|(a, b)| *a.max(b)).collect();
    let platform = Given { subject, things: Some(vec![left, right]), text: Some(regions()) };

    let t = things(&platform, &picture, true).unwrap();
    assert_eq!(t.len(), 1 + 2 + 2);
    let t: Vec<Vec<u8>> = t.iter().map(bytes).collect();
    // All of it: both things and the near text.
    assert!(t[0][50 * W + 25] == 255 && t[0][50 * W + 55] == 255 && t[0][50 * W + 70] > 200);
    assert!(t[1][50 * W + 25] == 255 && t[1][50 * W + 55] == 0);
    assert!(t[2][50 * W + 55] == 255 && t[2][50 * W + 25] == 0);
    // Each block of text on its own (the far one too, so a tap can keep it).
    let has = |m: &Vec<u8>, x: usize| m[50 * W + x] > 200;
    assert!(t[3..].iter().any(|m| has(m, 70) && !has(m, 160)));
    assert!(t[3..].iter().any(|m| has(m, 160) && !has(m, 70)));

    // Without text, only the platform's things.
    assert_eq!(things(&platform, &picture, false).unwrap().len(), 3);
}

#[test]
fn without_the_platforms_things_the_pieces_of_the_subject_are_things() {
    let picture = two_colours();
    let subject = mask(|x, y| if ((10..40).contains(&x) || (60..90).contains(&x)) && (30..70).contains(&y) { 255 } else { 0 });
    let platform = Given { subject, things: None, text: None };
    let t: Vec<Vec<u8>> = things(&platform, &picture, true).unwrap().iter().map(bytes).collect();
    assert_eq!(t.len(), 3);
    assert!(t[1][50 * W + 20] == 255 && t[1][50 * W + 70] == 0);
    assert!(t[2][50 * W + 70] == 255 && t[2][50 * W + 20] == 0);

    // One piece is no choice.
    let one = Given { subject: mask(|x, _| if x < 50 { 255 } else { 0 }), things: None, text: None };
    assert_eq!(things(&one, &picture, false).unwrap().len(), 1);
}

/// A dark card over x = 40..140, y = 20..80 and a small dark block at x = 160..190, y = 40..50,
/// on `backdrop`.
fn card(backdrop: impl Fn(usize, usize) -> [u8; 3]) -> Picture {
    rgba(|x, y| if ((40..140).contains(&x) && (20..80).contains(&y)) || ((160..190).contains(&x) && (40..50).contains(&y)) { [20, 20, 30] } else { backdrop(x, y) })
}

fn columns(x0: usize, x1: usize) -> Vec<u8> {
    mask(|x, y| if (x0..x1).contains(&x) && (20..80).contains(&y) { 255 } else { 0 })
}

#[test]
fn on_a_plain_backdrop_the_subject_grows_to_the_whole_of_what_it_covers_part_of() {
    let picture = card(|_, _| [250, 250, 250]);
    // The platform found the card's left part only.
    let platform = Given { subject: columns(40, 80), things: None, text: None };
    let m = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(m[50 * W + 120], 255);
    assert_eq!(m[50 * W + 139], 255);
    // The block it doesn't touch, and the backdrop, stay out.
    assert_eq!(m[45 * W + 175], 0);
    assert_eq!(m[50 * W + 150], 0);
    assert_eq!(m[10 * W + 10], 0);
}

#[test]
fn things_that_come_to_share_a_piece_become_one() {
    let picture = card(|_, _| [250, 250, 250]);
    let (left, right) = (columns(40, 60), columns(100, 120));
    let subject: Vec<u8> = left.iter().zip(&right).map(|(a, b)| *a.max(b)).collect();
    let platform = Given { subject, things: Some(vec![left, right]), text: None };
    let t: Vec<Vec<u8>> = things(&platform, &picture, false).unwrap().iter().map(bytes).collect();
    assert_eq!(t.len(), 2);
    assert!([50, 80, 130].iter().all(|&x| t[1][50 * W + x] == 255));
}

#[test]
fn a_soft_shadow_on_the_backdrop_stays_out() {
    // Right of the card, a shadow that lightens smoothly from dark grey to the backdrop.
    let picture = card(|x, y| if (140..170).contains(&x) && (20..80).contains(&y) { [(60 + (x - 140) * 13 / 2) as u8; 3] } else { [250, 250, 250] });
    let platform = Given { subject: columns(40, 80), things: None, text: None };
    let m = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(m[50 * W + 120], 255);
    assert_eq!(m[50 * W + 150], 0);
    assert_eq!(m[50 * W + 160], 0);
}

#[test]
fn a_caption_touching_the_subject_on_the_backdrop_comes_in_only_with_its_text() {
    // Strokes on the backdrop just under the card, touching it.
    let words = (50, 90, 80, 92);
    let picture = rgba(|x, y| if (40..140).contains(&x) && (20..80).contains(&y) { [20, 20, 30] } else { strokes(x, y, &[words]) });
    let text = mask(|x, y| if (48..92).contains(&x) && (80..94).contains(&y) { 255 } else { 0 });
    let platform = Given { subject: columns(40, 80), things: None, text: Some(text) };
    let without = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(without[50 * W + 120], 255);
    assert_eq!(without[86 * W + 50], 0);
    let with = bytes(&matte(&platform, &picture, true).unwrap());
    assert!(with[86 * W + 50] > 200);
}

#[test]
fn on_a_busy_backdrop_the_subject_stays_as_found() {
    let picture = card(|x, y| [(x * 37 % 256) as u8, (y * 53 % 256) as u8, ((x + y) * 29 % 256) as u8]);
    let platform = Given { subject: columns(40, 80), things: None, text: None };
    let m = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(m[50 * W + 120], 0);
}

#[test]
fn a_headline_and_the_small_print_beside_it_stay_apart() {
    // Strokes 20 high, then 3 below them two lines of small print 6 high, 2 apart.
    let big = (20, 120, 10, 30);
    let (small, small2) = ((20, 120, 33, 39), (20, 120, 41, 47));
    let picture = rgba(|x, y| strokes(x, y, &[big, small, small2]));
    let px = bytes_rgba(&picture);
    let lines = mask(|x, y| if (19..121).contains(&x) && [big, small, small2].iter().any(|&(_, _, y0, y1)| (y0..y1).contains(&y)) { 255 } else { 0 });
    let blocks = text_blocks(&px, W, H, &lines);
    assert_eq!(blocks.len(), 2);
    assert!(blocks.iter().any(|b| b.lines.y0 == 10 && b.lines.y1 == 29));
    assert!(blocks.iter().any(|b| b.lines.y0 == 33 && b.lines.y1 == 46));
}

#[test]
fn text_inside_the_subjects_box_but_away_from_it_stays_out() {
    let picture = rgba(|x, y| strokes(x, y, &[NEAR]));
    // Two blobs far apart; the text sits in the box around both, far from each.
    let subject = mask(|x, y| if ((10..30).contains(&x) && (75..95).contains(&y)) || ((150..190).contains(&x) && (5..25).contains(&y)) { 255 } else { 0 });
    let platform = Given { subject, things: None, text: Some(regions()) };
    let m = bytes(&matte(&platform, &picture, true).unwrap());
    assert!(m[50 * W + 70] < 50);
}

/// Letters 14 x 20 at x = 20 + 20k, y = 40..60: a dark ring 2 thick (an "o"), and inside the
/// last one another ring around a hole (its counter).
fn rings(x: usize, y: usize, letters: usize, solid: bool) -> [u8; 3] {
    let ring = |x0: usize, y0: usize, ww: usize, hh: usize| {
        (x0..x0 + ww).contains(&x) && (y0..y0 + hh).contains(&y) && (x < x0 + 2 || x >= x0 + ww - 2 || y < y0 + 2 || y >= y0 + hh - 2)
    };
    let dark = [20, 20, 30];
    for k in 0..letters {
        let x0 = 20 + 20 * k;
        if (x0..x0 + 14).contains(&x) && (40..60).contains(&y) {
            if solid && k > 0 {
                return dark;
            }
            if ring(x0, 40, 14, 20) || (k == letters - 1 && ring(x0 + 4, 46, 6, 8)) {
                return dark;
            }
        }
    }
    [245, 243, 240]
}

#[test]
fn outlined_letters_keep_their_fill_and_their_holes() {
    let line = mask(|x, y| if (16..140).contains(&x) && (36..64).contains(&y) { 255 } else { 0 });
    let platform = Given { subject: vec![0; W * H], things: None, text: Some(line) };
    // Six outlined letters: the fill inside each outline is kept, the last one's counter isn't.
    let m = bytes(&matte(&platform, &rings_picture(6, false), true).unwrap());
    assert!(m[45 * W + 27] > 200, "{}", m[45 * W + 27]);
    assert!(m[42 * W + 25 + 20 * 5] > 200);
    assert!(m[50 * W + 27 + 20 * 5] < 50, "{}", m[50 * W + 27 + 20 * 5]);
    // Plain text with one "o": the "o" keeps its hole.
    let m = bytes(&matte(&platform, &rings_picture(6, true), true).unwrap());
    assert!(m[50 * W + 27] < 50);
    assert!(m[50 * W + 47] > 200);
}

#[test]
fn a_small_hole_of_the_subjects_colour_fills_and_a_real_gap_stays() {
    // A red subject on blue; at (60, 50) a gap showing the blue behind, at (100, 50) red.
    let gap = |x: usize, y: usize| (58..62).contains(&x) && (48..52).contains(&y);
    let picture = rgba(|x, y| if (30..150).contains(&x) && (20..80).contains(&y) && !gap(x, y) { [200, 40, 30] } else { [30, 60, 200] });
    let hole = |x: usize, y: usize| gap(x, y) || ((98..102).contains(&x) && (48..52).contains(&y));
    let subject = mask(|x, y| if (30..150).contains(&x) && (20..80).contains(&y) && !hole(x, y) { 255 } else { 0 });
    let platform = Given { subject: subject.clone(), things: Some(vec![subject]), text: None };
    let m = bytes(&matte(&platform, &picture, false).unwrap());
    assert_eq!(m[50 * W + 100], 255);
    assert_eq!(m[50 * W + 60], 0);
    let t: Vec<Vec<u8>> = things(&platform, &picture, false).unwrap().iter().map(bytes).collect();
    assert_eq!(t[1][50 * W + 100], 255);
}

fn rings_picture(letters: usize, solid: bool) -> Picture {
    rgba(|x, y| rings(x, y, letters, solid))
}

fn bytes_rgba(p: &Picture) -> Vec<u8> {
    (0..p.height).flat_map(|y| p.plane_u8(0).unwrap().row(y)[..p.width * 4].to_vec()).collect()
}

#[test]
fn mattes_of_the_wrong_size_are_refused() {
    struct Small;
    impl Platform for Small {
        fn decode(&self, _: &[u8], _: usize) -> Result<Decoded, Error> {
            Err(Error::Unsupported("format"))
        }
        fn encode_heic(&self, _: &PictureRef<'_>, _: &Metadata, _: u8) -> Result<Vec<u8>, Error> {
            Err(Error::Unsupported("HEIC"))
        }
        fn subject_matte(&self, _: &PictureRef<'_>) -> Result<Picture, Error> {
            Ok(Picture::from_u8(3, 3, PixelFormat::new(Layout::Gray, 8), vec![255; 9]).unwrap())
        }
        fn text_path(&self, _: &str, _: &str, _: f64, _: f64, _: TextAlign) -> Result<Path, Error> {
            Err(Error::Unsupported("text"))
        }
    }
    assert_eq!(matte(&Small, &two_colours(), false).err(), Some(Error::Platform("a matte of the wrong size")));
}

