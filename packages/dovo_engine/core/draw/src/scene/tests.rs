use super::*;
use crate::paint::{ColorRamp, LinearGradient};
use crate::stroke::{Cap, Dash, Join};

/// A page with every kind of command: fills (both rules, solid and gradient), strokes, nested
/// clips, groups (isolated, knockout, with a blend mode), a soft mask, and shapes reaching past
/// every side of the page.
fn page(scene: &mut Scene) {
    let (w, h) = (scene.width() as f64, scene.height() as f64);
    scene.clear([1.0; 4]);
    let mut star = Path::new();
    for i in 0..7 {
        let a = (i * 3 % 7) as f64 * std::f64::consts::TAU / 7.0;
        let (x, y) = (w * 0.4 + 30.0 * a.sin(), h * 0.4 - 30.0 * a.cos());
        if i == 0 { star.move_to(x, y) } else { star.line_to(x, y) };
    }
    star.close();
    for rule in [FillRule::NonZero, FillRule::EvenOdd] {
        scene.fill(&star, &Transform::rotate(0.03), rule, Solid::rgba([0.8, 0.2, 0.1, 0.7]), Look::default());
    }
    let ramp = ColorRamp::from_stops(&[(0.0, [0.0, 0.0, 1.0, 1.0]), (1.0, [0.5, 0.5, 0.0, 0.5])]).unwrap();
    let g = LinearGradient::new(Point::new(0.0, 0.0), Point::new(w, h), ramp, [true, true], &Transform::IDENTITY).unwrap();
    scene.fill(&Path::ellipse(w * 0.6, h * 0.6, w * 0.7, 25.0), &Transform::IDENTITY, FillRule::NonZero, g, Look { opacity: 0.8, ..Look::default() });
    let stroke = Stroke { width: 3.5, cap: Cap::Round, join: Join::Miter, miter_limit: 4.0, dash: Some(Dash { array: vec![7.0, 3.0], phase: 2.0 }) };
    scene.push_clip(&Path::rect(5.5, 8.25, w - 20.0, h - 30.0), &Transform::IDENTITY, FillRule::NonZero);
    scene.push_clip(&Path::ellipse(w / 2.0, h / 2.0, w / 2.5, h / 2.5), &Transform::IDENTITY, FillRule::EvenOdd);
    scene.stroke(&star, &Transform::scale(1.4, 1.2), &stroke, Solid::rgba([0.0, 0.5, 0.0, 1.0]), Look::default());
    scene.stroke(&Path::rect(-40.0, -40.0, w + 80.0, h + 80.0), &Transform::IDENTITY, &Stroke { width: 0.0, ..stroke.clone() }, Solid::rgba([0.0, 0.0, 0.0, 1.0]), Look::default());
    scene.pop_clip();
    scene.push_group(true, false, Look { blend: Blend::Multiply, opacity: 0.7, mask: None });
    scene.fill(&Path::rect(-50.0, h * 0.3, w + 100.0, 20.0), &Transform::IDENTITY, FillRule::NonZero, Solid::rgba([1.0, 0.0, 0.0, 1.0]), Look::default());
    scene.push_group(false, true, Look::default());
    scene.fill(&Path::ellipse(w * 0.3, h * 0.7, 20.0, 30.0), &Transform::IDENTITY, FillRule::NonZero, Solid::rgba([0.0, 0.3, 1.0, 0.6]), Look::default());
    scene.fill(&Path::ellipse(w * 0.35, h * 0.72, 20.0, 30.0), &Transform::IDENTITY, FillRule::NonZero, Solid::rgba([0.0, 1.0, 0.3, 0.6]), Look { blend: Blend::Screen, ..Look::default() });
    scene.pop_group();
    scene.pop_group();
    scene.pop_clip();
    scene.begin_soft_mask();
    let ramp = ColorRamp::from_stops(&[(0.0, [0.0, 0.0, 0.0, 1.0]), (1.0, [1.0; 4])]).unwrap();
    let g = LinearGradient::new(Point::new(0.0, 0.0), Point::new(w, 0.0), ramp, [true, true], &Transform::IDENTITY).unwrap();
    scene.fill(&Path::rect(0.0, 0.0, w, h), &Transform::IDENTITY, FillRule::NonZero, g, Look::default());
    let mask = scene.end_soft_mask(MaskKind::Luminosity([0.0; 3]), Some(Box::new(|v: f32| v * v)));
    scene.fill(&Path::rect(10.0, h * 0.8, w * 2.0, h), &Transform::IDENTITY, FillRule::NonZero, Solid::rgba([0.2, 0.2, 0.9, 1.0]), Look { mask: Some(mask), ..Look::default() });
    // A path far off the page: one upright edge left of it covers whole rows.
    let mut far = Path::new();
    far.move_to(-1e7, h * 0.1).line_to(w * 0.5, h * 0.15).line_to(-1e7, h * 0.2).close();
    scene.fill(&far, &Transform::IDENTITY, FillRule::NonZero, Solid::rgba([0.5, 0.0, 0.5, 0.5]), Look::default());
}

fn whole(scene: &Scene) -> Vec<u8> {
    let mut c = Canvas::new(scene.width(), 0, scene.height());
    scene.draw(&mut c);
    let mut out = vec![0; scene.width() * scene.height() * 4];
    c.to_rgba8(&mut out);
    out
}

#[test]
fn bands_and_threads_give_the_whole_page() {
    let mut scene = Scene::new(97, 83);
    page(&mut scene);
    let want = whole(&scene);
    for (rows, threads) in [(1, 1), (4, 1), (7, 3), (16, 2), (32, 8), (83, 1), (200, 4)] {
        let mut out = vec![0; want.len()];
        scene.render_rgba8(rows, threads, &mut out);
        assert!(out == want, "bands of {rows} on {threads} threads");
    }
}

#[test]
fn the_scene_matches_drawing_directly() {
    // The scene keeps edges to 1/256 of a pixel; the canvas drawn directly is exact. They differ
    // by at most a step of 8 bits where an edge passes.
    let mut scene = Scene::new(64, 48);
    let mut c = Canvas::new(64, 0, 48);
    let mut disc = Path::ellipse(30.3, 20.7, 22.1, 15.3);
    disc.extend(&Path::rect(3.3, 30.1, 50.6, 9.45));
    let colour = Solid::rgba([0.1, 0.6, 0.3, 0.9]);
    for rule in [FillRule::NonZero, FillRule::EvenOdd] {
        scene.fill(&disc, &Transform::rotate(0.1), rule, colour, Look::default());
        c.fill(&disc, &Transform::rotate(0.1), rule, &colour, &Style::default());
    }
    let mut direct = vec![0; 64 * 48 * 4];
    c.to_rgba8(&mut direct);
    let recorded = whole(&scene);
    let worst = direct.iter().zip(&recorded).map(|(a, b)| a.abs_diff(*b)).max().unwrap();
    assert!(worst <= 1, "{worst}");
    assert!(direct.iter().zip(&recorded).filter(|(a, b)| a != b).count() < direct.len() / 20);
}

#[test]
fn far_and_broken_edges_are_cut_to_the_page() {
    let mut scene = Scene::new(20, 10);
    let mut p = Path::new();
    p.move_to(f64::NAN, 1.0).line_to(5.0, 5.0).line_to(1e300, -1e300).line_to(-1e300, 1e300).close();
    scene.fill(&p, &Transform::IDENTITY, FillRule::NonZero, Solid([1.0; 4]), Look::default());
    for i in 0..scene.edges() {
        assert!((-ONE as i32..=21 * ONE as i32).contains(&scene.x0[i]) && (-ONE as i32..=11 * ONE as i32).contains(&scene.y1[i]));
    }
    let mut out = vec![0; 20 * 10 * 4];
    scene.render_rgba8(3, 2, &mut out);
    assert_eq!(out, whole(&scene));
}
