//! Pixel compositing for 2D resources on the General Preview display path.

use super::*;

pub(crate) fn composite_resource_to_scanout(
    scanout: &mut [u8],
    scanout_width: u32,
    scanout_height: u32,
    resource: &GpuResource,
    view: Option<Rect>,
    rect: Rect,
) -> Option<Rect> {
    // Both SET_SCANOUT and RESOURCE_FLUSH are in resource coordinates. Clip
    // before subtracting the view origin, including when the display is smaller.
    let view = view.unwrap_or(Rect {
        x: 0,
        y: 0,
        width: scanout_width,
        height: scanout_height,
    });
    let x = rect.x.max(view.x);
    let y = rect.y.max(view.y);
    let right = rect
        .x
        .saturating_add(rect.width)
        .min(view.x.saturating_add(view.width.min(scanout_width)))
        .min(resource.width);
    let bottom = rect
        .y
        .saturating_add(rect.height)
        .min(view.y.saturating_add(view.height.min(scanout_height)))
        .min(resource.height);
    if right <= x || bottom <= y {
        return None;
    }
    let damage = Rect {
        x: x - view.x,
        y: y - view.y,
        width: right - x,
        height: bottom - y,
    };
    let row_bytes = damage.width as usize * 4;
    for row in 0..damage.height {
        let src = ((y + row) as usize * resource.width as usize + x as usize) * 4;
        let dst = ((damage.y + row) as usize * scanout_width as usize + damage.x as usize) * 4;
        convert_row_to_xrgb(
            &resource.host_pixels[src..src + row_bytes],
            &mut scanout[dst..dst + row_bytes],
            resource.format,
        );
    }
    Some(damage)
}

#[cfg(test)]
#[path = "compositor_2d_tests.rs"]
mod tests;
