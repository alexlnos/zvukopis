using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace Zvukopis;

public sealed partial class EditorPage
{
    private readonly Rectangle overviewCursor = new()
    {
        Width = 2, Height = 23, IsHitTestVisible = false, Fill = new SolidColorBrush(Microsoft.UI.Colors.OrangeRed)
    };
    private readonly Border viewport = new()
    {
        IsHitTestVisible = false, BorderBrush = (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"],
        BorderThickness = new Thickness(3, 1, 3, 1), Height = 23, CornerRadius = new CornerRadius(3)
    };
    private sealed record Pan(uint Pointer, double Offset, double Left, double Right, int Edge);
    private Pan? pan;
    private double? pendingOffset;

    private void DrawOverview()
    {
        if (Overview == null || Record.Media is not { Duration: > 0 } media || Overview.ActualWidth < 1) return;
        Overview.Children.Clear();
        var geometry = new PathGeometry();
        var scale = Overview.ActualWidth / media.Duration;
        foreach (var phrase in Record.Transcript.Phrases)
        {
            var line = new PathFigure { StartPoint = new Point(phrase.Start * scale, 11), IsClosed = false };
            line.Segments.Add(new LineSegment { Point = new Point(Math.Max(phrase.Start * scale + 1, phrase.End * scale - 1), 11) });
            geometry.Figures.Add(line);
        }
        Overview.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = geometry,
            Stroke = viewport.BorderBrush, StrokeThickness = 10, Opacity = .38, IsHitTestVisible = false });
        Overview.Children.Add(viewport);
        Overview.Children.Add(overviewCursor);
        ShowViewport();
    }

    private void ShowViewport()
    {
        if (Overview == null || Overview.ActualWidth < 1) return;
        var width = Overview.ActualWidth;
        viewport.Width = width / zoom;
        Canvas.SetLeft(viewport, Math.Clamp((pendingOffset ?? TimelineScroll.HorizontalOffset) /
            Math.Max(1, Timeline.Width), 0, 1 - 1d / zoom) * width);
    }

    private void TimelineScrolled(object sender, ScrollViewerViewChangedEventArgs e) => ShowViewport();

    private void ScrollTimeline(double offset)
    {
        pendingOffset = Math.Clamp(offset, 0, Math.Max(0, Timeline.Width - TimelineScroll.ViewportWidth));
        ShowViewport();
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (pendingOffset is not double value || disposed) return;
            pendingOffset = null;
            TimelineScroll.ChangeView(value, null, null, true);
            ShowViewport();
        });
    }

    private void ZoomAtCursor(int factor)
    {
        if (Record.Media is not { Duration: > 0 } media || !double.IsFinite(Timeline.Width)) return;
        var ratio = Position / media.Duration;
        var x = ratio * Timeline.Width - TimelineScroll.HorizontalOffset;
        if (x < 0 || x > TimelineScroll.ViewportWidth) x = TimelineScroll.ViewportWidth / 2;
        zoom = factor;
        DrawTimeline();
        ScrollTimeline(ratio * Timeline.Width - x);
    }

    private void CenterCursor_Click(object sender, RoutedEventArgs e)
    {
        if (Record.Media is not { Duration: > 0 } media) return;
        ScrollTimeline(Position * Timeline.Width / media.Duration - TimelineScroll.ViewportWidth / 2);
        Follow.IsChecked = true;
    }

    private void Overview_Pressed(object sender, PointerRoutedEventArgs e)
    {
        if (pan != null || Overview.ActualWidth < 1 || !double.IsFinite(Timeline.Width) ||
            !e.GetCurrentPoint(Overview).Properties.IsLeftButtonPressed || !Overview.CapturePointer(e.Pointer)) return;
        Follow.IsChecked = false;
        var x = e.GetCurrentPoint(Overview).Position.X;
        var left = Canvas.GetLeft(viewport);
        var right = left + viewport.Width;
        var grip = Math.Clamp(viewport.Width / 3, 2, 7);
        var edge = Math.Abs(x - left) < grip ? -1 : Math.Abs(x - right) < grip ? 1 : 0;
        var offset = x >= left && x <= right ? x - left : viewport.Width / 2;
        pan = new(e.Pointer.PointerId, offset, left, right, edge);
        if (edge == 0) Overview_Moved(sender, e);
        e.Handled = true;
    }

    private void Overview_Moved(object sender, PointerRoutedEventArgs e)
    {
        if (pan is not { } drag || drag.Pointer != e.Pointer.PointerId) return;
        var width = Overview.ActualWidth;
        var x = Math.Clamp(e.GetCurrentPoint(Overview).Position.X, 0, width);
        var left = x - drag.Offset;
        if (drag.Edge != 0)
        {
            var distance = drag.Edge < 0 ? drag.Right - x : x - drag.Left;
            var scale = (int)Math.Round(Math.Clamp(width / Math.Max(1, distance), 1, 64));
            if (scale != zoom) { zoom = scale; DrawTimeline(); }
            left = drag.Edge < 0 ? drag.Right - width / zoom : drag.Left;
        }
        ScrollTimeline(left / width * Timeline.Width);
        e.Handled = true;
    }

    private void Overview_Released(object sender, PointerRoutedEventArgs e)
    {
        if (pan?.Pointer != e.Pointer.PointerId) return;
        pan = null;
        Overview.ReleasePointerCapture(e.Pointer);
        e.Handled = true;
    }

    private void Timeline_ContextRequested(Microsoft.UI.Xaml.UIElement sender, ContextRequestedEventArgs args)
    {
        if (!args.TryGetPosition(Timeline, out var point) || Record.Media is not { Duration: > 0 } media ||
            !ReadyToLeave()) return;
        var index = TimelineEdit.Hit(Record.Transcript.Phrases, point.X * media.Duration / Math.Max(1, Timeline.Width));
        if (index < 0) return;
        var menu = new MenuFlyout();
        void EditEdge(string label, bool left)
        {
            var item = new MenuFlyoutItem { Text = Ui.T(label) };
            item.Click += (_, _) => { Phrases.SelectedIndex = index; SelectEdge(left); };
            menu.Items.Add(item);
        }
        EditEdge("Начало реплики · ← → 50 мс", true);
        EditEdge("Конец реплики · ← → 50 мс", false);
        var speaker = Record.Transcript.Phrases[index].Speaker;
        if (speaker < Record.Transcript.Names.Count) AddTrackActions(menu.Items, speaker);
        menu.ShowAt(Timeline, point);
        args.Handled = true;
    }

    private void TrackMenu_Click(object sender, RoutedEventArgs e)
    {
        if (Record.Transcript.Phrases.Count == 0 || !ReadyToLeave()) return;
        var menu = new MenuFlyout();
        foreach (var speaker in Record.Transcript.Phrases.Select(p => p.Speaker).Distinct().Order())
        {
            var track = new MenuFlyoutSubItem { Text = TrackLabel(Record.Transcript, speaker) };
            AddTrackActions(track.Items, speaker);
            menu.Items.Add(track);
        }
        menu.ShowAt(TrackMenu);
    }

    private static string TrackLabel(Transcript transcript, int speaker)
    {
        var label = transcript.Label(speaker);
        return string.IsNullOrEmpty(label) ? Ui.T("Спикер 1") : label;
    }

    private void AddTrackActions(IList<MenuFlyoutItemBase> items, int speaker)
    {
        var transcript = Record.Transcript;
        var start = transcript.Phrases.FindIndex(p => p.Speaker == speaker);
        void Add(string label, Func<Task> run)
        {
            var item = new MenuFlyoutItem { Text = Ui.T(label) };
            item.Click += async (_, _) =>
            {
                if (disposed || Record.Transcript != transcript || !ReadyToLeave()) return;
                try { await run(); }
                catch (Exception error) { ShowError(error); }
            };
            items.Add(item);
        }
        Add("Слушать с первой реплики", () =>
        {
            if (PlaybackGuard.Active) return Task.CompletedTask;
            ResetTimelineSelection();
            Phrases.SelectedIndex = start;
            Phrases.ScrollIntoView(rows[start]);
            SeekTo(transcript.Phrases[start].Start);
            Player.MediaPlayer?.Play();
            return Task.CompletedTask;
        });
        if (speaker < transcript.Names.Count && transcript.Names[speaker] == "Без подписи") return;
        Add("Переименовать дорожку…", async () =>
        {
            var field = new TextBox { Header = Ui.T("Имя спикера"), Text = TrackLabel(transcript, speaker) };
            if (!await Confirm("Переименовать дорожку", field, "Сохранить")) return;
            await ApplyTrackNames(transcript, new Dictionary<int, string> { [speaker] = field.Text.Trim() });
        });
        if (transcript.Names.Count >= 2)
            Add("Объединить дорожки…", () => { Phrases.SelectedIndex = start; return Structural("merge_speaker"); });
    }
}
