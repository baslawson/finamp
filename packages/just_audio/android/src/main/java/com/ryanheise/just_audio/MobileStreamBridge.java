package com.ryanheise.just_audio;

/** Tells the app which stream a {@link MobileStream} chose. Apart from it, as the app doesn't know the player's classes. */
public final class MobileStreamBridge {
    /** Told, on the main thread, the id of a song and whether its smaller stream was chosen. */
    public static volatile Listener listener;

    public interface Listener {
        void onChosen(String id, boolean mobile);
    }

    private MobileStreamBridge() {}
}
