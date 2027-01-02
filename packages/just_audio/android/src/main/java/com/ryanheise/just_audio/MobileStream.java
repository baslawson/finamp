package com.ryanheise.just_audio;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Handler;
import android.os.Looper;
import androidx.annotation.Nullable;
import androidx.media3.common.MediaItem;
import androidx.media3.common.Timeline;
import androidx.media3.datasource.TransferListener;
import androidx.media3.exoplayer.source.CompositeMediaSource;
import androidx.media3.exoplayer.source.MaskingMediaSource;
import androidx.media3.exoplayer.source.MediaPeriod;
import androidx.media3.exoplayer.source.MediaSource;
import androidx.media3.exoplayer.upstream.Allocator;
import java.io.File;
import java.io.IOException;
import java.io.UnsupportedEncodingException;
import java.net.URLDecoder;
import java.util.function.Supplier;

/**
 * A song with a second, smaller stream for mobile data. Which one plays is decided when the player starts to load it,
 * so a queue made on Wi-Fi needs no change when the phone leaves the house.
 */
public final class MobileStream extends CompositeMediaSource<Integer> {
    /** What the app added to a song's address, after the #: the smaller stream, the song's id, and a file kept of it. */
    static final class Address {
        final String uri;
        @Nullable final String mobile, id, kept;

        Address(String uri, @Nullable String mobile, @Nullable String id, @Nullable String kept) {
            this.uri = uri;
            this.mobile = mobile;
            this.id = id;
            this.kept = kept;
        }

        static Address of(String full) {
            final int hash = full.indexOf('#');
            if (hash < 0 || !full.startsWith("mobile=", hash + 1)) return new Address(full, null, null, null);
            String mobile = null, id = null, kept = null;
            for (String part : full.substring(hash + 1).split("&")) {
                final int is = part.indexOf('=');
                if (is < 0) continue;
                final String value;
                try {
                    value = URLDecoder.decode(part.substring(is + 1), "UTF-8");
                } catch (UnsupportedEncodingException | IllegalArgumentException e) {
                    continue;
                }
                switch (part.substring(0, is)) {
                    case "mobile": mobile = value; break;
                    case "id": id = value; break;
                    case "kept": kept = value; break;
                }
            }
            return new Address(full.substring(0, hash), mobile, id, kept);
        }

        /** A song that's kept on the phone costs no data, so that's the one to play. */
        boolean choosesMobile(boolean onMobileData) {
            return mobile != null && onMobileData && (kept == null || !new File(kept).exists());
        }
    }

    private final Context context;
    private final Address address;
    private final MediaSource original;
    private final Supplier<MediaSource> smaller;
    @Nullable private MediaSource chosen;
    /** Around {@link #chosen}: it can be asked for the song before that has been prepared, as after another choice. */
    @Nullable private MediaSource child;
    private boolean onMobile;
    private int periods;

    MobileStream(Context context, Address address, MediaSource original, Supplier<MediaSource> smaller) {
        this.context = context;
        this.address = address;
        this.original = original;
        this.smaller = smaller;
    }

    /** Whether what the phone is on is mobile data only. Of a VPN, Android also tells what it goes over. */
    static boolean onMobileData(Context context) {
        try {
            final ConnectivityManager manager = context.getSystemService(ConnectivityManager.class);
            final Network network = manager.getActiveNetwork();
            final NetworkCapabilities can = network == null ? null : manager.getNetworkCapabilities(network);
            return can != null
                    && can.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                    && !can.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    && !can.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET);
        } catch (RuntimeException e) {
            return false;
        }
    }

    @Override
    public MediaItem getMediaItem() {
        return original.getMediaItem();
    }

    @Override
    protected void prepareSourceInternal(@Nullable TransferListener mediaTransferListener) {
        super.prepareSourceInternal(mediaTransferListener);
        choose(address.choosesMobile(onMobileData(context)));
    }

    private void choose(boolean mobile) {
        onMobile = mobile;
        chosen = mobile ? smaller.get() : original;
        child = new MaskingMediaSource(chosen, /* useLazyPreparation= */ false);
        if (address.id != null) {
            new Handler(Looper.getMainLooper()).post(() -> {
                final MobileStreamBridge.Listener told = MobileStreamBridge.listener;
                if (told != null) told.onChosen(address.id, mobile);
            });
        }
        prepareChildSource(0, child);
    }

    /** The source around it keeps these to itself, and a song that can't be loaded would load forever. */
    @Override
    public void maybeThrowSourceInfoRefreshError() throws IOException {
        super.maybeThrowSourceInfoRefreshError();
        if (chosen != null) chosen.maybeThrowSourceInfoRefreshError();
    }

    @Override
    protected void onChildSourceInfoRefreshed(Integer childSourceId, MediaSource mediaSource, Timeline newTimeline) {
        refreshSourceInfo(newTimeline);
    }

    @Override
    public MediaPeriod createPeriod(MediaPeriodId id, Allocator allocator, long startPositionUs) {
        // Played before, and the phone may be on another network by now: a song stays prepared until it leaves the queue.
        if (periods == 0) {
            final boolean mobile = address.choosesMobile(onMobileData(context));
            if (mobile != onMobile) {
                releaseChildSource(0);
                choose(mobile);
            }
        }
        periods++;
        return child.createPeriod(id, allocator, startPositionUs);
    }

    @Override
    public void releasePeriod(MediaPeriod mediaPeriod) {
        child.releasePeriod(mediaPeriod);
        periods--;
    }

    @Override
    protected void releaseSourceInternal() {
        super.releaseSourceInternal();
        chosen = null;
        child = null;
        periods = 0;
    }
}
