package com.ryanheise.just_audio;

import java.util.concurrent.ConcurrentHashMap;

/** Immutable snapshots shared by the platform and audio threads. */
final class NormalizationSettings {
    static final class Value {
        final boolean enabled;
        final double gain, ceiling;
        Value(boolean enabled, double gainDb, double headroomDb) {
            this.enabled = enabled;
            gain = enabled ? Math.pow(10, Math.max(-60, Math.min(24, gainDb)) / 20) : 1;
            ceiling = Math.pow(10, (-1 - Math.max(0, Math.min(60, headroomDb))) / 20);
        }
    }
    /**
     * Which song a player's settings are for, and what comes after it. Songs are processed ahead of what's heard, and
     * the app only hears of a new song once it's heard itself: its gain has to be known before.
     */
    private static final class Songs {
        String track, nextTrack, seekTrack;
        Value next, seek;
        /** The song still heard, while the one after it is being processed already; otherwise null. */
        String heardTrack;
        Value heard;
        /** Whether something else is to come after the song heard than what's being processed, and what. */
        boolean changed;
        String changedTrack;
        Value changedNext;
    }
    private static final ConcurrentHashMap<String, Value> values = new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<String, Songs> songs = new ConcurrentHashMap<>();
    private static final Value OFF = new Value(false, 0, 0);
    static Value get(String id) { return values.getOrDefault(id, OFF); }
    static void set(String id, boolean enabled, double gain, double headroom) {
        if (id == null || !Double.isFinite(gain) || !Double.isFinite(headroom)) return;
        songs.remove(id);
        values.put(id, new Value(enabled, gain, headroom));
    }
    /** Null unless these numbers can be used. */
    static Value value(boolean enabled, double gain, double headroom) {
        return Double.isFinite(gain) && Double.isFinite(headroom) ? new Value(enabled, gain, headroom) : null;
    }
    /** The song heard is [track], and [nextTrack] (if any) comes after it. */
    static synchronized void set(String id, String track, Value value, String nextTrack, Value next) {
        if (id == null || track == null || value == null) return;
        Songs song = songs.computeIfAbsent(id, key -> new Songs());
        song.seek = null;
        if (song.heardTrack != null && song.heardTrack.equals(track)) {
            song.heard = value;
            // Changed settings count for the song being processed too.
            boolean same = song.track != null && song.track.equals(nextTrack);
            if (same && next != null) values.put(id, next);
            // The player throws away what it processed then, which may still be to come.
            song.changed = !same;
            song.changedTrack = same ? null : nextTrack;
            song.changedNext = same || nextTrack == null ? null : next;
            return;
        }
        song.heard = null;
        song.heardTrack = null;
        song.changed = false;
        song.track = track;
        song.nextTrack = nextTrack;
        song.next = nextTrack == null ? null : next;
        values.put(id, value);
    }
    /** [track] is about to be jumped to. */
    static synchronized void beforeSeek(String id, String track, Value value) {
        Songs song = id == null ? null : songs.get(id);
        if (song == null || track == null || value == null) return;
        song.seek = value;
        song.seekTrack = track;
    }
    /** The player is about to process the first sample of the song after this one. */
    static synchronized void startNext(String id) {
        Songs song = id == null ? null : songs.get(id);
        if (song == null || song.next == null || song.nextTrack.equals(song.track)) return;
        // Short songs: two can be under way before the first is heard. What's heard stays what it was.
        if (song.heardTrack == null) {
            song.heardTrack = song.track;
            song.heard = values.get(id);
        }
        values.put(id, song.next);
        song.track = song.nextTrack;
        song.nextTrack = null;
        song.next = null;
    }
    /** What was processed but not heard yet is thrown away: the song goes on from where it's heard, or another does. */
    static synchronized void onFlush(String id) {
        Songs song = id == null ? null : songs.get(id);
        if (song == null) return;
        if (song.seek != null) {
            values.put(id, song.seek);
            song.track = song.seekTrack;
            song.nextTrack = null;
            song.next = null;
        } else if (song.heardTrack != null) {
            song.nextTrack = song.changed ? song.changedTrack : song.track;
            song.next = song.changed ? song.changedNext : values.get(id);
            song.track = song.heardTrack;
            values.put(id, song.heard);
        }
        song.seek = null;
        song.heardTrack = null;
        song.heard = null;
        song.changed = false;
    }
    static synchronized void remove(String id) {
        values.remove(id);
        songs.remove(id);
    }
    /** Gives [to] the settings of [from], when [from] has any. */
    static void copy(String from, String to) {
        if (from == null || to == null) return;
        Value value = values.get(from);
        if (value != null) values.put(to, value);
    }
}
