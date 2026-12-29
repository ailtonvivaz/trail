using System.Buffers;

namespace TrailDesktop;

// Map coordinates are in pixels, east to the right and south down.
// The camera looks along the road, with altitude perpendicular to the map.
internal sealed class RideCamera
{
    const double Pitch = 50 * Math.PI / 180;
    readonly Vector forward, right;
    readonly double focal;
    readonly Point middle;
    internal readonly Rect Ground;
    readonly StreamGeometry footprint = new();

    internal RideCamera(double width, double height, Vector direction)
    {
        direction.Normalize();
        forward = direction;
        right = new Vector(-direction.Y, direction.X);
        middle = new Point(width / 2, height / 2);
        focal = Math.Max(width, height * 1.5);
        using (var path = footprint.Open())
        {
            path.BeginFigure(Offset(new Point()), true, true);
            path.LineTo(Offset(new Point(width, 0)), true, false);
            path.LineTo(Offset(new Point(width, height)), true, false);
            path.LineTo(Offset(new Point(0, height)), true, false);
        }
        Ground = footprint.Bounds;
    }

    internal bool Visible(Rect tile) => footprint.FillContainsWithDetail(new RectangleGeometry(tile)) != IntersectionDetail.Empty;

    internal Point Offset(Point screen)
    {
        var delta = screen - middle;
        double ahead = -delta.Y / (Math.Cos(Pitch) + delta.Y * Math.Sin(Pitch) / focal);
        return (Point)(right * (delta.X * (1 + ahead * Math.Sin(Pitch) / focal)) + forward * ahead);
    }

    internal Point Screen(Vector world)
    {
        double ahead = world * forward;
        double w = focal + ahead * Math.Sin(Pitch);
        if (w <= 0) return new(-100, -100);
        return middle + new Vector(world * right, -ahead * Math.Cos(Pitch)) * (focal / w);
    }

    // Each scanline intersects the ground at a fixed distance, so its
    // texture coordinates vary linearly across the entire row.
    internal BitmapSource Render(Drawing layer)
    {
        int width = (int)Math.Ceiling(middle.X * 2), height = (int)Math.Ceiling(middle.Y * 2);
        int stride = (int)Math.Ceiling(Ground.Width) + 2, rows = (int)Math.Ceiling(Ground.Height) + 2;
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen()) dc.DrawDrawing(layer);
        var texture = new RenderTargetBitmap(stride, rows, 96, 96, PixelFormats.Pbgra32);
        texture.Render(visual);
        var source = ArrayPool<int>.Shared.Rent(stride * rows);
        var target = ArrayPool<int>.Shared.Rent(width * height);
        try
        {
            texture.CopyPixels(source, stride * 4, 0);
            for (int y = 0; y < height; y++)
            {
                var start = Offset(new Point(0, y));
                var step = (Offset(new Point(width, y)) - start) / width;
                var p = start - Ground.TopLeft;
                for (int x = 0; x < width; x++, p += step)
                {
                    int col = (int)p.X, row = (int)p.Y;
                    int i = row * stride + col;
                    int u = (int)((p.X - col) * 256), v = (int)((p.Y - row) * 256);
                    target[y * width + x] = Blend(Blend(source[i], source[i + 1], u),
                        Blend(source[i + stride], source[i + stride + 1], u), v);
                }
            }
            return BitmapSource.Create(width, height, 96, 96, PixelFormats.Pbgra32, null, target, width * 4);
        }
        finally
        {
            ArrayPool<int>.Shared.Return(source);
            ArrayPool<int>.Shared.Return(target);
        }
    }

    static int Blend(int a, int b, int fraction)
    {
        const int mask = 0x00ff00ff;
        int redBlue = ((a & mask) * (256 - fraction) + (b & mask) * fraction) >> 8;
        int alphaGreen = ((a >> 8) & mask) * (256 - fraction) + ((b >> 8) & mask) * fraction;
        return (redBlue & mask) | (alphaGreen & ~mask);
    }
}
