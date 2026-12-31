using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.System;

namespace Zvukopis;

public sealed partial class EditorPage
{
    private sealed record Drag(uint Pointer, double Origin, int Anchor, bool Shift, bool? Left)
    {
        internal bool Moved { get; set; }
    }

    private Drag? gesture;
    private PhraseSelection? selection;
    private bool? selectedEdge;
    private readonly List<FrameworkElement> sparseMarkers = [];
    private readonly HashSet<int> marked = [];
    private readonly Border marker = new()
    {
        Height = 60, IsHitTestVisible = false, CornerRadius = new CornerRadius(4),
        BorderBrush = (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"],
        Child = new Rectangle { Opacity = .14, Fill = (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"] }
    };

    private void ShowBounds(double start, double end, bool group)
    {
        if (Record.Media is not { Duration: > 0 } media || !double.IsFinite(Timeline.Width)) return;
        var scale = Timeline.Width / media.Duration;
        Canvas.SetLeft(marker, start * scale);
        marker.Width = Math.Max(1, (end - start) * scale);
        marker.BorderThickness = group || marker.Width < 12 ? new Thickness(2) : new Thickness(5, 2, 5, 2);
        marker.Visibility = Visibility.Visible;
    }

    private void UpdateTimelineSelection()
    {
        foreach (var old in sparseMarkers) Timeline.Children.Remove(old);
        sparseMarkers.Clear();
        foreach (var index in marked)
            if (index < rows.Count && selection?.Indices.Contains(index) != true) rows[index].Marked = false;
        marked.Clear();
        if (selection != null)
            foreach (var index in selection.Indices)
                if (index < rows.Count) { rows[index].Marked = true; marked.Add(index); }
        PlaybackTools.Visibility = selection == null ? Visibility.Visible : Visibility.Collapsed;
        SelectionTools.Visibility = selection == null ? Visibility.Collapsed : Visibility.Visible;
        var phrases = Record.Transcript.Phrases;
        if (current < 0 || current >= phrases.Count)
        {
            marker.Visibility = Visibility.Collapsed;
            return;
        }
        var p = phrases[current];
        LineTitle.Text = Timing(current, p.Start, p.End);
        if (selection is { } range)
        {
            MergeRange.Content = $"{Ui.T("Объединить")} ({range.Count})";
            FillRange.Visibility = range.Count > 1 && range.Merge == null ? Visibility.Visible : Visibility.Collapsed;
            MergeRange.IsEnabled = range.Merge.HasValue;
            marker.Visibility = Visibility.Collapsed;
            if (range.Merge is { } block) ShowBounds(phrases[block.Start].Start, phrases[block.End - 1].End, true);
            else if (Record.Media is { Duration: > 0 } media && double.IsFinite(Timeline.Width))
            {
                var scale = Timeline.Width / media.Duration;
                foreach (var index in range.Indices)
                {
                    var line = phrases[index];
                    var item = new Border { Width = Math.Max(1, (line.End - line.Start) * scale), Height = 60,
                        BorderBrush = marker.BorderBrush, BorderThickness = new Thickness(2), IsHitTestVisible = false };
                    Canvas.SetLeft(item, line.Start * scale);
                    Timeline.Children.Add(item);
                    sparseMarkers.Add(item);
                }
            }
        }
        else
        {
            ShowBounds(p.Start, p.End, false);
            if (selectedEdge is bool left)
            {
                marker.BorderThickness = new Thickness(left ? 6 : 1, 1, left ? 1 : 6, 1);
                LineTitle.Text += left ? "   ◀" : "   ▶";
            }
        }
    }

    private static string Timing(int index, double start, double end)
    {
        static string Stamp(double seconds) =>
            TimeSpan.FromSeconds(seconds).ToString(seconds >= 3600 ? @"hh\:mm\:ss\.fff" : @"mm\:ss\.fff");
        return $"{Ui.T("Реплика")} {index + 1}   ·   {Stamp(start)} – {Stamp(end)}";
    }

    private void ResetTimelineSelection()
    {
        if (gesture != null)
        {
            gesture = null;
            Timeline.ReleasePointerCaptures();
        }
        selection = null;
        selectedEdge = null;
        UpdateTimelineSelection();
    }

    private void Timeline_Pressed(object sender, PointerRoutedEventArgs e)
    {
        if (gesture != null || disposed || Record.Media is not { Duration: > 0 } media || Timeline.ActualWidth <= 0) return;
        var point = e.GetCurrentPoint(Timeline);
        if (!point.Properties.IsLeftButtonPressed || !ReadyToLeave()) return;
        double x = point.Position.X, scale = Timeline.ActualWidth / media.Duration;
        var lines = Record.Transcript.Phrases;
        if (e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control))
        {
            var index = TimelineEdit.Hit(lines, x / scale);
            if (index >= 0) ToggleSelection(index, true);
            e.Handled = true;
            return;
        }
        var shift = current >= 0 && e.KeyModifiers.HasFlag(VirtualKeyModifiers.Shift);
        var edge = !shift && selection == null && current >= 0 ? TimelineEdit.Edge(lines[current], x, scale) : null;
        var anchor = shift ? selection?.Anchor ?? current : edge != null ? current : TimelineEdit.Hit(lines, x / scale);
        if (!Timeline.CapturePointer(e.Pointer)) return;
        gesture = new(e.Pointer.PointerId, x, anchor, shift, edge);
        e.Handled = true;
    }

    private void Timeline_Moved(object sender, PointerRoutedEventArgs e)
    {
        if (gesture is not { } drag || drag.Pointer != e.Pointer.PointerId) return;
        var x = e.GetCurrentPoint(Timeline).Position.X;
        if (!drag.Moved && Math.Abs(x - drag.Origin) < 3) return;
        if (!drag.Moved) Player.MediaPlayer?.Pause();
        drag.Moved = true;
        var lines = Record.Transcript.Phrases;
        var duration = Record.Media!.Duration;
        var seconds = x / Math.Max(1, Timeline.ActualWidth) * duration;
        if (drag.Left is bool left)
        {
            var (start, end) = TimelineEdit.Resize(lines, drag.Anchor, left, seconds, duration);
            ShowBounds(start, end, false);
            LineTitle.Text = Timing(drag.Anchor, start, end);
        }
        else if (drag.Anchor >= 0)
        {
            var head = TimelineEdit.Hit(lines, seconds);
            if (head < 0) return;
            var range = new TimelineRange(drag.Anchor, head);
            ShowBounds(lines[range.Start].Start, lines[range.End - 1].End, true);
        }
        e.Handled = true;
    }

    private void Timeline_Canceled(object sender, PointerRoutedEventArgs e)
    {
        if (gesture?.Pointer != e.Pointer.PointerId) return;
        gesture = null;
        UpdateTimelineSelection();
    }

    private async void Timeline_Released(object sender, PointerRoutedEventArgs e)
    {
        if (gesture is not { } drag || drag.Pointer != e.Pointer.PointerId) return;
        var x = e.GetCurrentPoint(Timeline).Position.X;
        gesture = null;
        Timeline.ReleasePointerCapture(e.Pointer);
        e.Handled = true;
        if (disposed) return;
        UpdateTimelineSelection();
        var record = Record;
        var duration = record.Media!.Duration;
        var lines = record.Transcript.Phrases;
        var seconds = Math.Clamp(x / Math.Max(1, Timeline.ActualWidth), 0, 1) * duration;
        if (drag.Left is bool left)
        {
            var i = drag.Anchor;
            SelectEdge(left);
            if (!drag.Moved) return;
            var (start, end) = TimelineEdit.Resize(lines, i, left, seconds, duration);
            if (start == lines[i].Start && end == lines[i].End) return;
            try
            {
                await ApplyStructural(record, "retime", new { op = "retime", index = i, start, end, duration }, i, 1, 1);
                SelectEdge(left);
                SeekTo(left ? start : end - .005);
            }
            catch (Exception error) { ShowError(error); }
            return;
        }
        var head = TimelineEdit.Hit(lines, seconds);
        if ((drag.Moved || drag.Shift) && drag.Anchor >= 0 && head >= 0 && head != drag.Anchor)
        {
            SelectRange(new TimelineRange(drag.Anchor, head));
            return;
        }
        ResetTimelineSelection();
        if (head >= 0)
        {
            Phrases.SelectedIndex = head;
            Phrases.ScrollIntoView(rows[head]);
        }
        SeekTo(seconds);
    }

    private void SelectRange(TimelineRange range)
    {
        Player.MediaPlayer?.Pause();
        Phrases.SelectedIndex = range.Anchor;
        Phrases.ScrollIntoView(rows[range.Head]);
        selection = new();
        selection.Set(range.Anchor, range.Head);
        selectedEdge = null;
        UpdateTimelineSelection();
    }

    private void ExtendSelection_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (current < 0 || !ReadyToLeave()) return;
        var head = (selection?.Head ?? current) + (sender.Key == VirtualKey.Up ? -1 : 1);
        SelectRange(new TimelineRange(selection?.Anchor ?? current, Math.Clamp(head, 0, rows.Count - 1)));
        args.Handled = true;
    }

    private void ClearRange_Click(object sender, RoutedEventArgs e) => ResetTimelineSelection();

    private void ToggleSelection(int index, bool includeCurrent)
    {
        Player.MediaPlayer?.Pause();
        selectedEdge = null;
        if (selection == null)
        {
            selection = new();
            if (includeCurrent && current >= 0 && current != index) selection.Toggle(current);
        }
        selection.Toggle(index);
        if (selection.Count == 0) selection = null;
        UpdateTimelineSelection();
    }

    private void MarkPhrase_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { DataContext: PhraseRow row } box) return;
        var index = rows.IndexOf(row);
        if (index < 0 || !ReadyToLeave()) { box.IsChecked = row.Marked; return; }
        ToggleSelection(index, false);
    }

    private void FillRange_Click(object sender, RoutedEventArgs e)
    {
        selection?.Fill();
        UpdateTimelineSelection();
    }

    private void SelectEdge(bool left)
    {
        Player.MediaPlayer?.Pause();
        selection = null;
        selectedEdge = left;
        TimelineScroll.Focus(FocusState.Programmatic);
        UpdateTimelineSelection();
    }

    private async void Timeline_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (selectedEdge is not bool left || current < 0 || e.Key is not (VirtualKey.Left or VirtualKey.Right) ||
            !IsEnabled || !ReadyToLeave()) return;
        e.Handled = true;
        int i = current;
        var record = Record;
        var duration = record.Media!.Duration;
        var lines = record.Transcript.Phrases;
        var (start, end) = TimelineEdit.Nudge(lines, i, left, e.Key == VirtualKey.Right, duration);
        if (start == lines[i].Start && end == lines[i].End) return;
        try
        {
            await ApplyStructural(record, "retime", new { op = "retime", index = i, start, end, duration }, i, 1, 1);
            SeekTo(left ? start : end - .005);
            SelectEdge(left);
        }
        catch (Exception error) { ShowError(error); }
    }

    private async void MergeRange_Click(object sender, RoutedEventArgs e)
    {
        if (selection == null || !ReadyToLeave()) return;
        try { await Structural("merge"); }
        catch (Exception error) { ShowError(error); }
    }
}
