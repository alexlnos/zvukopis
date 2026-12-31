namespace Zvukopis;

// A contiguous selection can be dragged in either direction. The core uses
// an exclusive upper bound, and the earliest speaker survives the merge.
internal readonly record struct TimelineRange(int Anchor, int Head)
{
    internal int Start => Math.Min(Anchor, Head);
    internal int End => Math.Max(Anchor, Head) + 1;
    internal int Count => End - Start;
}

// The editing selection is independent of the playhead. A sparse selection
// must be filled explicitly before submitting an exclusive range to Rust.
internal sealed class PhraseSelection
{
    internal SortedSet<int> Indices { get; } = [];
    internal int Count => Indices.Count;
    internal int Head { get; private set; }
    internal int Anchor { get; private set; }
    internal TimelineRange? Merge => Count >= 2 && Indices.Max - Indices.Min + 1 == Count
        ? new TimelineRange(Indices.Min, Indices.Max) : null;
    internal void Toggle(int index)
    {
        if (Indices.Add(index)) Anchor = Head = index;
        else
        {
            Indices.Remove(index);
            if (Anchor == index) Anchor = Indices.Max;
            Head = Anchor;
        }
    }
    internal void Set(int anchor, int head)
    {
        Anchor = anchor;
        Head = head;
        var range = new TimelineRange(anchor, head);
        Indices.Clear();
        Indices.UnionWith(Enumerable.Range(range.Start, range.Count));
    }
    internal void Fill() { if (Count > 1) Set(Indices.Min, Indices.Max); }
}

internal static class TimelineEdit
{
    internal static (double Start, double End) Nudge(IReadOnlyList<Phrase> phrases, int index, bool left,
        bool forward, double duration)
    {
        var edge = left ? phrases[index].Start : phrases[index].End;
        return Resize(phrases, index, left, edge + (forward ? .05 : -.05), duration);
    }

    internal static int Hit(IReadOnlyList<Phrase> phrases, double time)
    {
        int lo = 0, hi = phrases.Count;
        while (lo < hi)
        {
            int mid = lo + (hi - lo) / 2;
            if (phrases[mid].End <= time) lo = mid + 1; else hi = mid;
        }
        return lo < phrases.Count && phrases[lo].Start <= time ? lo : -1;
    }

    // Keep a click in the middle usable even at low zoom.
    internal static bool? Edge(Phrase p, double x, double scale)
    {
        double left = Math.Abs(x - p.Start * scale), right = Math.Abs(x - p.End * scale);
        double grip = Math.Clamp((p.End - p.Start) * scale / 3, 2, 8);
        return Math.Min(left, right) <= grip ? left <= right : null;
    }

    // Preview only. The authoritative check and word timing update happen
    // in the same Rust retime operation used by the numeric editor.
    internal static (double Start, double End) Resize(IReadOnlyList<Phrase> phrases, int index,
        bool left, double time, double duration)
    {
        var p = phrases[index];
        var minimum = left ? (index == 0 ? 0 : phrases[index - 1].End) : p.Start + .12;
        var maximum = left ? p.End - .12 : (index + 1 == phrases.Count ? duration : phrases[index + 1].Start);
        if (maximum < minimum) return (p.Start, p.End);
        var value = Math.Clamp(Math.Round(time, 3), minimum, maximum);
        return left ? (value, p.End) : (p.Start, value);
    }
}
