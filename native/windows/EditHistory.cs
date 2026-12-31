namespace Zvukopis;

// A change never captures job state, media, chat or the rest of the transcript.
internal abstract record EditChange
{
    internal abstract EditChange Apply(Recording target);

    internal sealed record Title(string Value) : EditChange
    {
        internal override EditChange Apply(Recording target)
        {
            var inverse = new Title(target.Title);
            target.Title = Value;
            return inverse;
        }
    }

    internal sealed record Line(Guid Id, string Text, List<double>? Starts, int Speaker, bool? Manual, List<string> Names,
                                bool MinutesStale) : EditChange
    {
        internal static Line From(Transcript transcript, int index, bool stale)
        {
            var p = transcript.Phrases[index];
            return new(p.Id, p.Text, p.WordStarts, p.Speaker, p.ManualSpeaker, transcript.Names, stale);
        }

        internal override EditChange Apply(Recording target)
        {
            var index = target.Transcript.Phrases.FindIndex(p => p.Id == Id);
            if (index < 0) throw new InvalidOperationException("Расшифровка изменилась.");
            var inverse = From(target.Transcript, index, target.MinutesStale);
            var copy = target.Transcript.EditPhrase(index);
            copy.Phrases[index].Text = Text;
            copy.Phrases[index].WordStarts = Starts;
            copy.Phrases[index].Speaker = Speaker;
            copy.Phrases[index].ManualSpeaker = Manual;
            copy.Names = Names;
            target.Transcript = copy;
            target.MinutesStale = MinutesStale;
            return inverse;
        }
    }

    internal sealed record Range(int Index, Guid[] Expected, Phrase[] Replacement, bool Stale) : EditChange
    {
        internal static Range From(Transcript previous, Transcript next, int index, int remove, int add) =>
            new(index, previous.Phrases.GetRange(index, remove).Select(p => p.Id).ToArray(),
                next.Phrases.GetRange(index, add).ToArray(), true);

        internal override EditChange Apply(Recording target)
        {
            var old = target.Transcript;
            if (Index < 0 || Index > old.Phrases.Count - Expected.Length ||
                !old.Phrases.Skip(Index).Take(Expected.Length).Select(p => p.Id).SequenceEqual(Expected))
                throw new InvalidDataException("Расшифровка изменилась.");
            var inverse = new Range(Index, Replacement.Select(p => p.Id).ToArray(),
                old.Phrases.GetRange(Index, Expected.Length).ToArray(), target.MinutesStale);
            var copy = new Transcript { Names = old.Names, Extra = old.Extra, Phrases = new(old.Phrases) };
            copy.Phrases.RemoveRange(Index, Expected.Length);
            copy.Phrases.InsertRange(Index, Replacement);
            target.Transcript = copy;
            target.MinutesStale = Stale;
            return inverse;
        }
    }

    internal sealed record Voices(Guid[] Ids, SpeakerPlan Plan, bool Diarize, bool Stale, bool?[]? Manual = null,
        int? Limit = null) : EditChange
    {
        internal static Voices From(Recording record, SpeakerPlan plan) =>
            new(record.Transcript.Phrases.Select(p => p.Id).ToArray(), plan, true, true);

        internal override EditChange Apply(Recording target)
        {
            var old = target.Transcript;
            if (!old.Phrases.Select(p => p.Id).SequenceEqual(Ids) || Plan.Speakers.Count != Ids.Length ||
                Plan.Speakers.Any(i => i < 0 || i >= Math.Max(1, Plan.Names.Count)) ||
                Manual != null && Manual.Length != Ids.Length)
                throw new InvalidDataException("Расшифровка изменилась.");
            var inverse = new Voices(Ids, new SpeakerPlan {
                Names = old.Names, Speakers = old.Phrases.Select(p => p.Speaker).ToList()
            }, target.Diarize, target.MinutesStale, Manual == null ? null : old.Phrases.Select(p => p.ManualSpeaker).ToArray(),
                Limit.HasValue ? target.SpeakerCount ?? 0 : null);
            var next = new Transcript { Names = Plan.Names, Extra = old.Extra };
            for (var i = 0; i < Ids.Length; i++)
            {
                var p = old.Phrases[i].Copy();
                p.Speaker = Plan.Speakers[i];
                if (Manual != null) p.ManualSpeaker = Manual[i];
                next.Phrases.Add(p);
            }
            target.Transcript = next;
            target.Diarize = Diarize;
            if (Limit.HasValue) target.SpeakerCount = Limit == 0 ? null : Limit;
            target.MinutesStale = Stale;
            return inverse;
        }
    }
}

internal sealed class SpeakerReview
{
    private readonly Transcript original;
    private readonly bool?[] manual;
    internal readonly SpeakerPlan Proposal;
    internal readonly List<int> Changed = [];
    internal bool AllowsSelection => original.Names.Count > 0 && original.Names.SequenceEqual(Proposal.Names);
    internal int Protected => manual.Count(p => p == true);

    internal SpeakerReview(Transcript original, SpeakerPlan detected, bool keepManual)
    {
        this.original = original;
        var phrases = original.Phrases;
        if (detected.Speakers.Count != phrases.Count || detected.Speakers.Any(s => s < 0 || s >= detected.Names.Count))
            throw new InvalidDataException("Расшифровка изменилась.");
        const string unknown = "Без подписи";
        // A detection cluster has no persistent ID. Match by speech duration
        // and allow at most one new cluster to claim each previous track.
        var claims = new List<(int Voice, int Track, double Seconds)>();
        foreach (var cluster in Enumerable.Range(0, phrases.Count).GroupBy(i => detected.Speakers[i]))
        {
            if (detected.Names[cluster.Key] == unknown) continue;
            var support = cluster.Select(i => phrases[i])
                .Where(p => p.Speaker >= 0 && p.Speaker < original.Names.Count && original.Names[p.Speaker] != unknown)
                .GroupBy(p => p.Speaker).Select(g => (Track: g.Key, Seconds: g.Sum(p => p.End - p.Start)))
                .OrderByDescending(s => s.Seconds).ToList();
            if (support.Count > 0 && support[0].Seconds >= .6 * support.Sum(s => s.Seconds))
                claims.Add((cluster.Key, support[0].Track, support[0].Seconds));
        }
        if (detected.Speakers.All(s => detected.Names[s] == unknown))
            throw new InvalidDataException("Не удалось определить голоса. Прежняя разметка сохранена.");
        var assigned = new Dictionary<int, int>();
        var taken = new HashSet<int>();
        foreach (var claim in claims.OrderByDescending(c => c.Seconds))
            if (taken.Add(claim.Track)) assigned[claim.Voice] = claim.Track;
        var names = original.Names.ToList();
        var owners = new int[phrases.Count];
        manual = new bool?[phrases.Count];
        for (var i = 0; i < phrases.Count; ++i)
        {
            var p = phrases[i];
            var voice = detected.Speakers[i];
            if (keepManual && p.ManualSpeaker == true && original.Names.Count > 0)
            {
                manual[i] = true;
                owners[i] = p.Speaker;
                continue;
            }
            if (!assigned.TryGetValue(voice, out var owner))
            {
                var label = detected.Names[voice] == unknown ? unknown : "";
                owner = label == unknown ? names.IndexOf(unknown) : -1;
                if (owner == -1) { owner = names.Count; names.Add(label); }
                assigned.Add(voice, owner);
            }
            owners[i] = owner;
        }
        var map = new Dictionary<int, int>();
        Proposal = new SpeakerPlan();
        foreach (var index in owners.Distinct().Order().OrderBy(i => names[i] == unknown))
        {
            map.Add(index, map.Count);
            var name = names[index];
            Proposal.Names.Add(name.Length == 0 || name == $"Спикер {index + 1}" ? $"Спикер {map.Count}" : name);
        }
        var next = new Transcript { Names = Proposal.Names };
        for (var i = 0; i < phrases.Count; i++)
        {
            int after = map[owners[i]], before = phrases[i].Speaker;
            Proposal.Speakers.Add(after);
            if (before != after || original.Label(before) != next.Label(after) ||
                (phrases[i].ManualSpeaker == true) != (manual[i] == true)) Changed.Add(i);
        }
    }

    internal EditChange.Voices Accept(HashSet<int> selected, int limit)
    {
        var speakers = Proposal.Speakers.ToList();
        var flags = manual.ToArray();
        if (AllowsSelection)
        {
            if (!Changed.Any(selected.Contains)) throw new InvalidOperationException("Выберите изменения.");
            foreach (var i in Changed.Where(i => !selected.Contains(i)))
            {
                speakers[i] = original.Phrases[i].Speaker;
                flags[i] = original.Phrases[i].ManualSpeaker;
            }
        }
        var final = new SpeakerPlan { Names = Proposal.Names, Speakers = speakers };
        return new EditChange.Voices(original.Phrases.Select(p => p.Id).ToArray(), final, true, true, flags, limit);
    }
}

internal enum EditAction { Edit, Undo, Redo }

internal sealed class EditHistory(CoreLibrary library, Guid id)
{
    private const int Limit = 64;
    private readonly List<EditChange> undo = new();
    private readonly List<EditChange> redo = new();
    internal bool CanUndo => undo.Count > 0;
    internal bool CanRedo => redo.Count > 0;
    internal event Action? Applied;
    internal void Reset() { undo.Clear(); redo.Clear(); }
    internal void ForgetTitles()
    {
        undo.RemoveAll(change => change is EditChange.Title);
        redo.RemoveAll(change => change is EditChange.Title);
    }

    internal async Task<bool> ApplyAsync(EditAction action, EditChange? edit = null)
    {
        var source = action == EditAction.Undo ? undo : redo;
        var change = action == EditAction.Edit ? edit ?? throw new ArgumentNullException(nameof(edit)) : source[^1];
        EditChange? inverse = null;
        await library.CommitAsync(candidate => inverse = change.Apply(candidate.Edit(id)));
        if (action == EditAction.Edit) redo.Clear();
        else source.RemoveAt(source.Count - 1);
        var destination = action == EditAction.Undo ? redo : undo;
        if (destination.Count == Limit) destination.RemoveAt(0);
        destination.Add(inverse!);
        Applied?.Invoke();
        return change is EditChange.Title;
    }
}
