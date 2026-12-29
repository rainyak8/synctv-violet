//! Rank a small batch of decoded video frames, not container artwork.
//! YUV4MPEG2 provides the actual scaled dimensions and fixed-size luma planes.
pub(super) const MAX_OUTPUT: usize = 8 * 1024 * 1024;
const MAX_FRAMES: usize = 10;

/// For long videos, skip likely opening titles until the viewer has seen
/// enough to anchor on their position. Stay clear of the final credits.
/// Return None for clips so the original short-video fallback still applies.
pub(super) fn scene_time(duration: f64, played: f64, preroll: f64) -> Option<f64> {
    if !duration.is_finite() || duration < 180.0 || !played.is_finite() || played < 0.0 {
        return None;
    }
    let earliest = (duration * 0.1).min(600.0);
    Some((played - preroll).clamp(earliest, duration * 0.9))
}

pub(super) struct Scene<'a> {
    pub width: usize,
    pub height: usize,
    pub pixels: &'a [u8],
}

fn line<'a>(remaining: &mut &'a [u8]) -> Option<&'a str> {
    let end = remaining.iter().take(256).position(|&b| b == b'\n')?;
    let result = std::str::from_utf8(&remaining[..end]).ok()?;
    *remaining = &remaining[end + 1..];
    Some(result)
}

pub(super) fn pick(mut decoded: &[u8]) -> Option<Scene<'_>> {
    if decoded.len() > MAX_OUTPUT {
        return None;
    }
    let header = line(&mut decoded)?.strip_prefix("YUV4MPEG2 ")?;
    let value = |key: char| header.split_whitespace().find_map(|s| s.strip_prefix(key));
    let width: usize = value('W')?.parse().ok()?;
    let height: usize = value('H')?.parse().ok()?;
    if !(32..=960).contains(&width)
        || !(18..=540).contains(&height)
        || width % 2 != 0
        || height % 2 != 0
        || !matches!(value('C')?, "420" | "420jpeg" | "420mpeg2" | "420paldv")
    {
        return None;
    }
    let size = width * height;
    let mut best = None;
    for _ in 0..MAX_FRAMES {
        if decoded.is_empty() {
            break;
        }
        let tag = line(&mut decoded)?;
        if tag != "FRAME" && !tag.starts_with("FRAME ") {
            return None;
        }
        let (pixels, remaining) = decoded.split_at_checked(size * 3 / 2)?;
        decoded = remaining;
        let Some(score) = quality(&pixels[..size], width, height) else {
            continue;
        };
        if best.as_ref().is_none_or(|(previous, _)| score > *previous) {
            best = Some((
                score,
                Scene {
                    width,
                    height,
                    pixels,
                },
            ));
        }
    }
    if !decoded.is_empty() {
        return None;
    }
    best.map(|(_, scene)| scene)
}

fn quality(luma: &[u8], width: usize, height: usize) -> Option<usize> {
    // A white logo on black and the inverse both lack spatial coverage.
    // A single subtitle line or a dim letterbox should not win on edges alone.
    let stride = if width >= 480 { 3 } else { 1 };
    let mut histogram = [0usize; 32];
    let mut tiles = [0usize; 40];
    let (mut count, mut sharp, mut central, mut contrast) = (0, 0, 0, 0);
    for y in (1..height - 2).step_by(stride) {
        let row = y * width;
        let ty = y * 5 / height;
        for x in (1..width - 2).step_by(stride) {
            let index = row + x;
            let sample = luma[index];
            histogram[usize::from(sample / 8)] += 1;
            count += 1;
            let horizontal = sample.abs_diff(luma[index + 2]);
            let vertical = sample.abs_diff(luma[index + width * 2]);
            let gradient = usize::from(horizontal.max(vertical));
            contrast += gradient.min(64);
            if gradient >= 14 {
                let tx = x * 8 / width;
                tiles[ty * 8 + tx] += 1;
                sharp += 1;
                if (1..=3).contains(&ty) && (2..=5).contains(&tx) {
                    central += 1;
                }
            }
        }
    }
    // Local gradients at two-pixel distance distinguish actual detail from
    // a blurred transition with a large global brightness range.
    if histogram[..5].iter().sum::<usize>() * 100 >= count * 82
        || histogram
            .windows(2)
            .any(|pair| (pair[0] + pair[1]) * 100 > count * 91)
        || sharp * 400 < count
    {
        return None;
    }
    let mut coverage = 0;
    let mut rows = 0;
    for row in tiles.as_chunks::<8>().0 {
        let active = row.iter().filter(|&&n| n * 8000 >= count).count();
        coverage += active;
        rows += usize::from(active > 0);
    }
    if coverage < 6 || rows < 2 || central * 2000 < count {
        return None;
    }
    Some((contrast + 8 * sharp + 16 * central) * 100 / count + coverage * 12)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scene_time_respects_credits_progress_and_short_clips() {
        assert_eq!(scene_time(1440.0, 0.0, 2.5), Some(144.0));
        assert_eq!(scene_time(3600.0, 52.0, 1.0), Some(360.0));
        assert_eq!(scene_time(3600.0, 151.0, 1.0), Some(360.0));
        assert_eq!(scene_time(3600.0, 361.0, 1.0), Some(360.0));
        assert_eq!(scene_time(3600.0, 362.0, 1.0), Some(361.0));
        assert_eq!(scene_time(86400.0, 52.0, 1.0), Some(600.0));
        assert_eq!(scene_time(7200.0, 4545.0, 1.0), Some(4544.0));
        assert_eq!(scene_time(1440.0, 1439.0, 2.5), Some(1296.0));
        assert_eq!(scene_time(30.0, 12.0, 2.5), None);
        assert_eq!(scene_time(f64::INFINITY, 12.0, 2.5), None);
        assert_eq!(scene_time(300.0, f64::NAN, 1.0), None);
        assert_eq!(scene_time(300.0, -1.0, 1.0), None);
    }

    fn stream(frames: &[Vec<u8>]) -> Vec<u8> {
        let mut result = b"YUV4MPEG2 W64 H36 F12:1 Ip C420mpeg2\n".to_vec();
        for pixels in frames {
            result.extend_from_slice(b"FRAME\n");
            result.extend(pixels);
            result.extend([128; 64 * 36 / 2]);
        }
        result
    }

    #[test]
    fn excludes_empty_logo_subtitle_and_defocused_candidates() {
        let mut logo = vec![240; 64 * 36];
        let mut caption = vec![16; 64 * 36];
        let mut blur = vec![0; 64 * 36];
        let mut clear = vec![0; 64 * 36];
        for (i, value) in clear.iter_mut().enumerate() {
            let (x, y) = (i % 64, i / 64);
            if (28..36).contains(&x) && (14..22).contains(&y) {
                logo[i] = 24;
            }
            if (28..32).contains(&y) && x % 3 != 0 {
                caption[i] = 240;
            }
            blur[i] = u8::try_from(x * 3 + 16).expect("in range");
            *value = if (x / 5 + y / 4) % 2 == 0 { 63 } else { 185 };
        }
        let mut frames = vec![vec![0; 64 * 36], logo, caption, blur];
        assert!(pick(&stream(&frames)).is_none());
        frames.push(clear.clone());
        let bytes = stream(&frames);
        let selected = pick(&bytes).expect("sharp frame");
        assert_eq!(&selected.pixels[..64 * 36], clear);
        assert!(pick(&bytes[..bytes.len() - 1]).is_none());
        assert!(pick(b"YUV4MPEG2 W65536 H2 C420\nFRAME\n").is_none());
        assert!(pick(b"YUV4MPEG2 W64 H36 C420p10\nFRAME\n").is_none());
    }
}
