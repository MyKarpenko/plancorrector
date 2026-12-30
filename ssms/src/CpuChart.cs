using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;

namespace PlanCorrector.Ssms
{
    /// <summary>CPU per run over time: the better plan, the regressed plan, and any other plans of the query.</summary>
    public sealed class CpuChart : FrameworkElement
    {
        sealed class Series { public string Name; public Color Color; public List<CpuPoint> Points; }

        const double Left = 56, Right = 16, Top = 28, Bottom = 24;
        List<Series> series = new List<Series>();
        string message = "";
        bool dark;
        CpuPoint hover;

        public CpuChart() { MinHeight = 150; ClipToBounds = true; }

        public bool Dark { set { dark = value; Recolor(); InvalidateVisual(); } }

        public void Clear(string text) { series = new List<Series>(); hover = null; message = text; InvalidateVisual(); }

        public void Show(Finding f, List<CpuPoint> points)
        {
            // Colors follow the role of a plan, so they stay the same when a series is missing.
            series = new List<Series>
            {
                new Series { Name = $"Better plan {f.BetterPlan}", Points = points.Where(p => p.PlanId == f.BetterPlan).ToList() },
                new Series { Name = $"Regressed plan {f.RegressedPlan}", Points = points.Where(p => p.PlanId == f.RegressedPlan).ToList() },
                new Series
                {
                    Name = "Other plans",
                    Points = points.Where(p => p.PlanId != f.BetterPlan && p.PlanId != f.RegressedPlan).GroupBy(p => p.Time)
                        .Select(g => new CpuPoint { Time = g.Key, Runs = g.Sum(p => p.Runs), CpuMs = g.Sum(p => p.CpuMs * p.Runs) / g.Sum(p => p.Runs) }).ToList()
                }
            };
            Recolor();
            message = points.Count == 0 ? "Query Store has no runs of this query in the last 7 days." : "";
            hover = null;
            InvalidateVisual();
        }

        void Recolor()
        {
            var colors = dark ? new[] { "#338ced", "#e76624", "#00a888" } : new[] { "#257de0", "#f47230", "#00b894" };
            for (var i = 0; i < series.Count; i++) series[i].Color = (Color)ColorConverter.ConvertFromString(colors[i]);
        }

        IEnumerable<CpuPoint> All => series.SelectMany(s => s.Points);
        double XOf(DateTime t)
        {
            DateTime a = All.Min(p => p.Time), b = All.Max(p => p.Time);
            var width = Math.Max(1, ActualWidth - Left - Right);
            return a == b ? Left + width / 2 : Left + 8 + (width - 16) * (t - a).Ticks / (b - a).Ticks;
        }
        double YOf(double v, double max) => ActualHeight - Bottom - (ActualHeight - Top - Bottom) * v / max;

        /// <summary>The next 1, 2, 2.5 or 5 times a power of ten, so that the axis has round numbers.</summary>
        static double NiceMax(double v)
        {
            if (v <= 0) return 1;
            var unit = Math.Pow(10, Math.Floor(Math.Log10(v)));
            return new[] { 1, 2, 2.5, 5, 10 }.First(m => m * unit >= v * 0.9999) * unit;
        }

        protected override void OnRender(DrawingContext dc)
        {
            Brush ink = Frozen(dark ? "#efefef" : "#191919"), muted = Frozen(dark ? "#9c9c9c" : "#666666");
            dc.DrawRectangle(Brushes.Transparent, null, new Rect(RenderSize));   // makes the whole area receive the mouse
            if (!All.Any()) { dc.DrawText(Text(message, muted, 12), new Point(8, 8)); return; }

            var surface = Frozen(dark ? "#191919" : "#ffffff");
            var grid = new Pen(Frozen(dark ? "#303030" : "#e7e7e7"), 1);
            var axis = new Pen(Frozen(dark ? "#474747" : "#c2c2c2"), 1);
            var max = NiceMax(All.Max(p => p.CpuMs));

            double x = Left;
            foreach (var s in series.Where(s => s.Points.Count > 0))
            {
                dc.DrawEllipse(new SolidColorBrush(s.Color), null, new Point(x + 4, 11), 4, 4);
                var label = Text(s.Name, ink, 12);
                dc.DrawText(label, new Point(x + 13, 3));
                x += label.Width + 31;
            }
            for (var i = 0; i <= 4; i++)
            {
                var y = Math.Round(YOf(max * i / 4, max)) + 0.5;
                dc.DrawLine(i == 0 ? axis : grid, new Point(Left, y), new Point(ActualWidth - Right, y));
                var label = Text((max * i / 4).ToString("#,0.##") + (i == 4 ? " ms" : ""), muted, 11);
                dc.DrawText(label, new Point(Left - 6 - label.Width, y - label.Height / 2));
            }
            DateTime first = All.Min(p => p.Time), last = All.Max(p => p.Time);
            var format = first.Date == last.Date ? "HH:mm" : "MMM d HH:mm";
            var start = Text(first.ToString(format), muted, 11);
            var single = first == last;
            dc.DrawText(start, new Point(single ? XOf(first) - start.Width / 2 : Left, ActualHeight - Bottom + 5));
            if (!single)
            {
                var end = Text(last.ToString(format), muted, 11);
                dc.DrawText(end, new Point(ActualWidth - Right - end.Width, ActualHeight - Bottom + 5));
            }

            foreach (var s in series)
            {
                var brush = new SolidColorBrush(s.Color);
                for (var i = 1; i < s.Points.Count; i++)
                    dc.DrawLine(new Pen(brush, 2), At(s.Points[i - 1], max), At(s.Points[i], max));
                foreach (var p in s.Points)
                    dc.DrawEllipse(brush, new Pen(surface, 2), At(p, max), p == hover ? 7 : 5, p == hover ? 7 : 5);
            }

            if (hover == null) return;
            var owner = series.First(s => s.Points.Contains(hover));
            var tip = Text($"{owner.Name}\n{hover.Time:MMM d HH:mm}\n{hover.CpuMs:#,0.0} ms CPU per run\n{hover.Runs:#,0} runs", ink, 12);
            var at = At(hover, max);
            var left = at.X + 14 + tip.Width + 16 > ActualWidth ? at.X - tip.Width - 30 : at.X + 14;
            var box = new Rect(Math.Max(0, left), Math.Max(0, Math.Min(at.Y - tip.Height / 2, ActualHeight - tip.Height - 12)), tip.Width + 16, tip.Height + 12);
            dc.DrawRoundedRectangle(surface, axis, box, 4, 4);
            dc.DrawText(tip, new Point(box.X + 8, box.Y + 6));
        }

        Point At(CpuPoint p, double max) => new Point(XOf(p.Time), YOf(p.CpuMs, max));

        protected override void OnMouseMove(MouseEventArgs e)
        {
            CpuPoint nearest = null;
            if (All.Any())
            {
                var mouse = e.GetPosition(this);
                var max = NiceMax(All.Max(p => p.CpuMs));
                nearest = All.OrderBy(p => (At(p, max) - mouse).LengthSquared).First();
                if ((At(nearest, max) - mouse).Length > 40) nearest = null;
            }
            if (nearest != hover) { hover = nearest; InvalidateVisual(); }
        }

        protected override void OnMouseLeave(MouseEventArgs e) { hover = null; InvalidateVisual(); }

        FormattedText Text(string s, Brush b, double size) => new FormattedText(s, CultureInfo.CurrentCulture, FlowDirection.LeftToRight,
            new Typeface("Segoe UI"), size, b, VisualTreeHelper.GetDpi(this).PixelsPerDip);
        static Brush Frozen(string hex) { var b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex)); b.Freeze(); return b; }
    }
}
