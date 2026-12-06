use super::*;
use crate::paint::{ColorRamp, LinearGradient, Solid};
use crate::geom::Point;

const RED: [f32; 4] = [1.0, 0.0, 0.0, 1.0];
const BLUE: [f32; 4] = [0.0, 0.0, 1.0, 1.0];
const WHITE: [f32; 4] = [1.0; 4];

fn rect(x: f64, y: f64, w: f64, h: f64) -> Path {
    Path::rect(x, y, w, h)
}

fn px(c: &mut Canvas, x: usize, y: usize) -> [f32; 4] {
    let (top, width) = (c.top(), c.width());
    c.pixels()[(y - top) * width + x]
}

fn close(a: [f32; 4], b: [f32; 4], tol: f32) -> bool {
    a.iter().zip(b).all(|(x, y)| (x - y).abs() <= tol)
}

#[test]
fn fills_cover_exact_areas() {
    let mut c = Canvas::new(10, 0, 10);
    c.fill(&rect(1.25, 2.5, 3.5, 1.75), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style::default());
    assert_eq!(px(&mut c, 2, 3), RED);
    assert!(close(px(&mut c, 1, 3), [0.75, 0.0, 0.0, 0.75], 1e-6));
    assert!(close(px(&mut c, 1, 2), [0.375, 0.0, 0.0, 0.375], 1e-6));
    let total: f32 = c.pixels().iter().map(|p| p[3]).sum();
    assert!((total - 3.5 * 1.75).abs() < 1e-4);
    let mut bytes = vec![0u8; 400];
    c.to_rgba8(&mut bytes);
    assert_eq!(&bytes[(3 * 10 + 1) * 4..][..4], &[191, 0, 0, 191]);
}

/// A busy scene of fills, strokes, clips, groups and a soft mask.
fn scene(c: &mut Canvas) {
    c.clear([1.0; 4]);
    let t = Transform::rotate(0.3).then(&Transform::translate(20.0, 5.0));
    c.fill(&Path::ellipse(30.0, 30.0, 25.0, 18.0), &Transform::IDENTITY, FillRule::EvenOdd, &Solid([0.2, 0.4, 0.6, 1.0]), &Style::default());
    c.push_clip(&Path::ellipse(40.0, 40.0, 30.0, 30.0), &Transform::IDENTITY, FillRule::NonZero);
    let g = LinearGradient::new(Point::new(0.0, 0.0), Point::new(60.0, 0.0), ColorRamp::from_fn(64, |t| [t as f32, 0.5, 1.0 - t as f32, 1.0]), [true, true], &t).unwrap();
    c.fill(&rect(0.0, 0.0, 50.0, 40.0), &t, FillRule::NonZero, &g, &Style { blend: Blend::Multiply, ..Style::default() });
    c.push_group(Group { isolated: false, knockout: true, style: Style { opacity: 0.8, ..Style::default() } });
    c.stroke(&Path::ellipse(35.0, 35.0, 20.0, 12.0), &Transform::IDENTITY, &Stroke { width: 5.0, ..Stroke::default() }, &Solid([0.0, 0.5, 0.0, 0.5]), &Style::default());
    c.fill(&rect(20.0, 20.0, 30.0, 30.0), &Transform::IDENTITY, FillRule::NonZero, &Solid([0.5, 0.0, 0.0, 0.5]), &Style::default());
    c.pop_group();
    c.pop_clip();
    c.begin_soft_mask();
    c.fill(&rect(0.0, 0.0, 80.0, 80.0), &Transform::IDENTITY, FillRule::NonZero, &g, &Style::default());
    let m = c.end_soft_mask(MaskKind::Luminosity([0.0; 3]), None);
    c.fill(&rect(5.0, 50.0, 70.0, 25.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(BLUE), &Style { soft_mask: Some(m), ..Style::default() });
}

#[test]
fn bands_are_the_whole_page() {
    let (w, h) = (80, 80);
    let mut whole = Canvas::new(w, 0, h);
    scene(&mut whole);
    let mut band = Canvas::new(w, 0, 1);
    for (top, rows) in [(0, 7), (7, 13), (20, 1), (21, 40), (61, 19)] {
        band.reset(top, rows);
        scene(&mut band);
        for y in top..top + rows {
            for x in 0..w {
                assert_eq!(px(&mut band, x, y), px(&mut whole, x, y), "({x}, {y})");
            }
        }
    }
}

#[test]
fn clips_nest_and_anti_alias() {
    let mut c = Canvas::new(20, 0, 20);
    c.push_clip(&rect(2.5, 0.0, 15.0, 20.0), &Transform::IDENTITY, FillRule::NonZero);
    c.push_clip(&rect(0.0, 5.0, 20.0, 10.25), &Transform::IDENTITY, FillRule::NonZero);
    c.fill(&rect(0.0, 0.0, 20.0, 20.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style::default());
    assert_eq!(px(&mut c, 10, 10), RED);
    assert_eq!(px(&mut c, 10, 2), [0.0; 4]);
    assert!(close(px(&mut c, 2, 10), [0.5, 0.0, 0.0, 0.5], 1e-6));
    assert!(close(px(&mut c, 2, 15), [0.125, 0.0, 0.0, 0.125], 1e-6));
    c.pop_clip();
    c.fill(&rect(0.0, 0.0, 20.0, 20.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(BLUE), &Style::default());
    assert_eq!(px(&mut c, 10, 2), BLUE);
    assert_eq!(px(&mut c, 0, 2), [0.0; 4]);
    c.pop_clip();
    // A clip that covers nothing clips everything.
    c.push_clip(&Path::new(), &Transform::IDENTITY, FillRule::NonZero);
    c.fill(&rect(0.0, 0.0, 20.0, 20.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style::default());
    assert_eq!(px(&mut c, 0, 2), [0.0; 4]);
}

#[test]
fn blend_modes_composite_like_the_formulas() {
    for blend in Blend::ALL {
        let mut c = Canvas::new(4, 0, 1);
        c.clear([0.2, 0.3, 0.1, 0.5]);
        let s = [0.6, 0.1, 0.9, 1.0];
        c.fill(&rect(0.0, 0.0, 4.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba(s), &Style { blend, opacity: 0.7, soft_mask: None });
        let want = compose(s.map(|v| v * 0.7), [0.2, 0.3, 0.1, 0.5], blend, Operator::SourceOver);
        assert!(close(px(&mut c, 1, 0), want, 1e-6), "{blend:?}");
    }
}

#[test]
fn isolated_groups_composite_as_one() {
    // Two overlapping opaque squares at half opacity: drawn alone the overlap shows both; as a
    // group at half opacity the overlap is the top square at half.
    let draw = |c: &mut Canvas, style: &Style| {
        c.fill(&rect(0.0, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), style);
        c.fill(&rect(3.0, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(BLUE), style);
    };
    let mut alone = Canvas::new(10, 0, 4);
    alone.clear(WHITE);
    draw(&mut alone, &Style { opacity: 0.5, ..Style::default() });
    assert!(close(px(&mut alone, 4, 1), [0.5, 0.25, 0.75, 1.0], 1e-6));
    let mut grouped = Canvas::new(10, 0, 4);
    grouped.clear(WHITE);
    grouped.push_group(Group { isolated: true, knockout: false, style: Style { opacity: 0.5, ..Style::default() } });
    draw(&mut grouped, &Style::default());
    grouped.pop_group();
    assert!(close(px(&mut grouped, 4, 1), [0.5, 0.5, 1.0, 1.0], 1e-6));
    assert!(close(px(&mut grouped, 1, 1), [1.0, 0.5, 0.5, 1.0], 1e-6));
    assert_eq!(px(&mut grouped, 9, 1), WHITE);
}

#[test]
fn non_isolated_groups_take_their_backdrop_out() {
    // Elements multiplied onto the backdrop inside a non-isolated group, the group put down
    // normally at full opacity, give what drawing them without the group gives.
    let draw = |c: &mut Canvas| {
        let style = Style { blend: Blend::Multiply, opacity: 0.6, soft_mask: None };
        c.fill(&Path::ellipse(5.0, 5.0, 4.3, 3.1), &Transform::IDENTITY, FillRule::NonZero, &Solid([0.3, 0.8, 0.5, 1.0]), &style);
        c.fill(&rect(2.5, 1.5, 6.0, 5.0), &Transform::IDENTITY, FillRule::NonZero, &Solid([0.9, 0.2, 0.4, 0.8]), &style);
    };
    let backdrop = |c: &mut Canvas| {
        c.clear([0.1, 0.2, 0.3, 0.6]);
        c.fill(&rect(0.0, 0.0, 4.0, 10.0), &Transform::IDENTITY, FillRule::NonZero, &Solid([0.7, 0.6, 0.0, 1.0]), &Style::default());
    };
    let mut direct = Canvas::new(10, 0, 10);
    backdrop(&mut direct);
    draw(&mut direct);
    let mut grouped = Canvas::new(10, 0, 10);
    backdrop(&mut grouped);
    grouped.push_group(Group::default());
    draw(&mut grouped);
    grouped.pop_group();
    for (a, b) in direct.pixels().iter().zip(grouped.pixels()) {
        assert!(close(*a, *b, 1e-5), "{a:?} {b:?}");
    }
}

#[test]
fn knockout_groups_replace_within_each_shape() {
    // Two half-transparent squares in a knockout group: where they overlap only the second
    // shows over the backdrop; with anti-aliased edges, by the edge's coverage.
    let mut c = Canvas::new(12, 0, 4);
    c.clear(WHITE);
    c.push_group(Group { isolated: true, knockout: true, style: Style::default() });
    c.fill(&rect(0.0, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba([1.0, 0.0, 0.0, 0.5]), &Style::default());
    c.fill(&rect(3.5, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba([0.0, 0.0, 1.0, 0.5]), &Style::default());
    c.pop_group();
    let red = [1.0, 0.5, 0.5, 1.0];
    let blue = [0.5, 0.5, 1.0, 1.0];
    assert!(close(px(&mut c, 1, 1), red, 1e-6));
    assert!(close(px(&mut c, 5, 1), blue, 1e-6));
    assert!(close(px(&mut c, 8, 1), blue, 1e-6));
    // Half of pixel 3 is the blue square's: half red, half blue.
    assert!(close(px(&mut c, 3, 1), [0.75, 0.5, 0.75, 1.0], 1e-6), "{:?}", px(&mut c, 3, 1));
    // Non-isolated knockout: the same over the backdrop.
    let mut d = Canvas::new(12, 0, 4);
    d.clear(WHITE);
    d.push_group(Group { isolated: false, knockout: true, style: Style::default() });
    d.fill(&rect(0.0, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba([1.0, 0.0, 0.0, 0.5]), &Style::default());
    d.fill(&rect(3.5, 0.0, 6.0, 4.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba([0.0, 0.0, 1.0, 0.5]), &Style::default());
    d.pop_group();
    for (a, b) in c.pixels().iter().zip(d.pixels()) {
        assert!(close(*a, *b, 1e-6), "{a:?} {b:?}");
    }
}

#[test]
fn soft_masks_from_alpha_and_luminosity() {
    // A mask that is a left-to-right ramp, by alpha and by luminosity (over black).
    let ramp = |c: &mut Canvas, opaque: bool| {
        let colour = |t: f64| if opaque { [t as f32, t as f32, t as f32, 1.0] } else { [1.0, 1.0, 1.0, t as f32] };
        let g = LinearGradient::new(Point::new(0.0, 0.0), Point::new(10.0, 0.0), ColorRamp::from_fn(256, colour), [false; 2], &Transform::IDENTITY).unwrap();
        c.fill(&rect(0.0, 0.0, 10.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &g, &Style::default());
    };
    for kind in [MaskKind::Alpha, MaskKind::Luminosity([0.0; 3])] {
        let mut c = Canvas::new(10, 0, 1);
        c.begin_soft_mask();
        ramp(&mut c, kind != MaskKind::Alpha);
        let m = c.end_soft_mask(kind, None);
        c.fill(&rect(0.0, 0.0, 10.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style { soft_mask: Some(m), ..Style::default() });
        for x in 0..10 {
            let t = (x as f32 + 0.5) / 10.0;
            assert!(close(px(&mut c, x, 0), [t, 0.0, 0.0, t], 2e-3), "{kind:?} {x}: {:?}", px(&mut c, x, 0));
        }
    }
    // A luminosity mask over a white backdrop with nothing drawn is all 1; a transfer function
    // inverts it.
    let mut c = Canvas::new(4, 0, 1);
    c.begin_soft_mask();
    let m = c.end_soft_mask(MaskKind::Luminosity([1.0; 3]), Some(&|v: f32| 1.0 - v));
    assert!(m.values().iter().all(|&v| v.abs() < 1e-6));
    // The soft mask's group sees no outer clip, and the clip comes back after.
    let mut c = Canvas::new(4, 0, 1);
    c.push_clip(&rect(0.0, 0.0, 1.0, 1.0), &Transform::IDENTITY, FillRule::NonZero);
    c.begin_soft_mask();
    c.fill(&rect(0.0, 0.0, 4.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(WHITE), &Style::default());
    let m = c.end_soft_mask(MaskKind::Alpha, None);
    assert_eq!(m.values(), &[1.0; 4]);
    c.fill(&rect(0.0, 0.0, 4.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style::default());
    assert_eq!((px(&mut c, 0, 0), px(&mut c, 2, 0)), (RED, [0.0; 4]));
}

#[test]
fn groups_inside_knockout_groups_keep_their_shape() {
    // An isolated group holding one half-covered pixel, inside a knockout group, knocks out what
    // is below by half.
    let mut c = Canvas::new(4, 0, 1);
    c.clear(WHITE);
    c.push_group(Group { isolated: true, knockout: true, style: Style::default() });
    c.fill(&rect(0.0, 0.0, 4.0, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(RED), &Style::default());
    c.push_group(Group { isolated: true, knockout: false, style: Style::default() });
    c.fill(&rect(0.0, 0.0, 1.5, 1.0), &Transform::IDENTITY, FillRule::NonZero, &Solid::rgba([0.0, 0.0, 1.0, 0.5]), &Style::default());
    c.pop_group();
    c.pop_group();
    // Pixel 0: the blue at half alone over white, knocking the red out.
    assert!(close(px(&mut c, 0, 0), [0.5, 0.5, 1.0, 1.0], 1e-6), "{:?}", px(&mut c, 0, 0));
    // Pixel 1: half of it knocked out to blue over white, half still red.
    assert!(close(px(&mut c, 1, 0), [0.75, 0.25, 0.5, 1.0], 1e-6), "{:?}", px(&mut c, 1, 0));
    assert_eq!(px(&mut c, 2, 0), RED);
}

#[test]
fn pages_drawn_on_threads_are_the_whole_page() {
    let (w, h) = (80, 80);
    let mut whole = Canvas::new(w, 0, h);
    scene(&mut whole);
    let mut want = vec![0u8; w * h * 4];
    whole.to_rgba8(&mut want);
    for (rows, threads) in [(7, 1), (7, 3), (1, 8), (80, 2), (200, 4)] {
        let mut got = vec![1u8; w * h * 4];
        render_rgba8(w, h, rows, threads, scene, &mut got);
        assert!(got == want, "{rows} rows on {threads} threads");
    }
}

#[test]
fn solid_chunks_are_the_pixels() {
    // Chunks covered whole keep one colour; the same drawing onto unpacked pixels must give the
    // same bits, edges, overlaps and translucency included.
    let draw = |c: &mut Canvas, unpack: bool| {
        c.clear([0.25, 0.5, 0.0, 0.5]);
        for (i, (x, a)) in [(0.0, 1.0), (3.3, 0.6), (9.75, 0.3), (17.0, 1.0), (1.5, 0.9)].into_iter().enumerate() {
            if unpack {
                c.pixels();
            }
            let colour = [0.1 * i as f32 * a, 0.7 * a, 0.3 * a, a];
            c.fill(&rect(x, x * 0.5, 30.0 + x, 9.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(colour), &Style { opacity: 0.8, ..Style::default() });
            c.fill(&rect(x + 2.0, 12.0, 40.0, 3.0), &Transform::IDENTITY, FillRule::NonZero, &Solid(colour), &Style::default());
        }
    };
    let (mut a, mut b) = (Canvas::new(61, 0, 20), Canvas::new(61, 0, 20));
    draw(&mut a, false);
    draw(&mut b, true);
    let bits = |c: &mut Canvas| c.pixels().iter().flatten().map(|v| v.to_bits()).collect::<Vec<_>>();
    assert_eq!(bits(&mut a), bits(&mut b));
    let (mut x, mut y) = (vec![0u8; 61 * 20 * 4], vec![0u8; 61 * 20 * 4]);
    a.to_rgba8(&mut x);
    b.to_rgba8(&mut y);
    assert!(x == y);
    // Reset brings every chunk back to transparent.
    a.reset(0, 20);
    a.to_rgba8(&mut x);
    assert!(x.iter().all(|&v| v == 0));
}

#[test]
fn bands_of_a_dashed_stroke_are_the_whole_page() {
    // A band outlines only the dashes near it, so its fill's window starts at another column
    // than the whole page's; coverage must not depend on that (it once did, in the last bits).
    let mut path = Path::new();
    path.move_to(0.0, 0.0);
    path.line_to(36.75, 77.75);
    path.line_to(77.75, -28.5);
    let stroke = Stroke { width: 1e-9, cap: crate::stroke::Cap::Butt, join: crate::stroke::Join::Miter, miter_limit: 40.75, dash: Some(crate::stroke::Dash { array: vec![17.25, 10.625], phase: 31.75 }) };
    let draw = |c: &mut Canvas| {
        c.stroke(&path, &Transform::IDENTITY, &stroke, &Solid([0.9, 0.2, 0.9, 1.0]), &Style { blend: Blend::Luminosity, opacity: 0.125, soft_mask: None });
        c.stroke(&path, &Transform::IDENTITY, &Stroke { width: 0.3, ..stroke.clone() }, &Solid(RED), &Style::default());
    };
    let (w, h) = (27, 28);
    let mut whole = Canvas::new(w, 0, h);
    draw(&mut whole);
    let want: Vec<u32> = whole.pixels().iter().flatten().map(|v| v.to_bits()).collect();
    let mut band = Canvas::new(w, 0, 1);
    for top in 0..h {
        band.reset(top, 1);
        draw(&mut band);
        let got: Vec<u32> = band.pixels().iter().flatten().map(|v| v.to_bits()).collect();
        assert!(got == want[top * w * 4..(top + 1) * w * 4], "row {top}");
    }
}
