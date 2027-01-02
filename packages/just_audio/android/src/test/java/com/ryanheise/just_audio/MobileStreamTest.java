package com.ryanheise.just_audio;

import java.io.File;
import java.net.URLEncoder;

/** What a song's address says about its smaller stream, and when that one is chosen. */
public final class MobileStreamTest {
    public static void main(String[] args) throws Exception {
        MobileStream.Address plain = MobileStream.Address.of("https://music.example/Items/1/File?ApiKey=k");
        check(plain.uri.equals("https://music.example/Items/1/File?ApiKey=k"), "an address without one stays as it is");
        check(!plain.choosesMobile(true), "nothing to choose");
        MobileStream.Address other = MobileStream.Address.of("https://music.example/song.mp3#t=10");
        check(other.uri.endsWith("#t=10") && other.mobile == null, "another fragment isn't ours");

        String small = "https://music.example/Audio/1/main.m3u8?ApiKey=k&audioBitRate=128000&x=a+b%20c";
        File kept = File.createTempFile("kept", ".audio");
        String full = "https://music.example/Items/1/File?ApiKey=k#mobile=" + URLEncoder.encode(small, "UTF-8")
                + "&id=session-1&kept=" + URLEncoder.encode(kept.getPath(), "UTF-8");
        MobileStream.Address both = MobileStream.Address.of(full);
        check(both.uri.equals("https://music.example/Items/1/File?ApiKey=k"), "the song's own address is left");
        check(small.equals(both.mobile), "the smaller stream comes through whole");
        check("session-1".equals(both.id), "the id comes through");
        check(!both.choosesMobile(false), "Wi-Fi plays the original");
        check(!both.choosesMobile(true), "a song kept on the phone costs no data");
        check(kept.delete(), "gone");
        check(both.choosesMobile(true), "mobile data plays the smaller one");
        System.out.println("MobileStreamTest passed");
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
