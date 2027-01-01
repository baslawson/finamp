package com.unicornsonlsd.finamp;

import java.util.Calendar;
import java.util.GregorianCalendar;
import java.util.TimeZone;

/** When an alarm rings. Run with ./gradlew :app:testAlarmTimes */
public final class AlarmTimesTest {
    private static final int WEEKDAYS = 31, WEEKEND = 96, ONCE = 0, MONDAY = 1;

    private static Calendar at(int year, int month, int day, int hour, int minute) {
        return new GregorianCalendar(year, month - 1, day, hour, minute);
    }

    private static void check(String what, Calendar expected, int hour, int minute, int days, int skip, Calendar now) {
        long next = AlarmTimes.next(hour, minute, days, skip, now);
        if (next != expected.getTimeInMillis()) {
            Calendar got = Calendar.getInstance();
            got.setTimeInMillis(next);
            throw new AssertionError(what + ": expected " + expected.getTime() + " but got " + got.getTime());
        }
    }

    public static void main(String[] args) {
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Amsterdam"));
        // 1 January 2027 is a Friday.
        Calendar friday = at(2027, 1, 1, 8, 0);
        check("later today", at(2027, 1, 1, 9, 0), 9, 0, ONCE, 0, friday);
        check("earlier today is tomorrow", at(2027, 1, 2, 7, 0), 7, 0, ONCE, 0, friday);
        check("this very minute is tomorrow", at(2027, 1, 2, 8, 0), 8, 0, ONCE, 0, friday);
        check("weekdays after Friday morning", at(2027, 1, 4, 6, 30), 6, 30, WEEKDAYS, 0, friday);
        check("the weekend", at(2027, 1, 2, 9, 0), 9, 0, WEEKEND, 0, friday);
        check("Sunday is a day too", at(2027, 1, 3, 9, 0), 9, 0, WEEKEND, 0, at(2027, 1, 2, 9, 0));
        check("skipped", at(2027, 1, 5, 6, 30), 6, 30, WEEKDAYS, 20270104, friday);
        check("skipped with one day a week", at(2027, 1, 11, 6, 30), 6, 30, MONDAY, 20270104, friday);
        check("skipped later the same day", at(2027, 1, 4, 9, 0), 9, 0, WEEKDAYS, 20270101, friday);
        check("a skip that's over", at(2027, 1, 4, 6, 30), 6, 30, WEEKDAYS, 20261230, friday);
        check("once isn't skipped", at(2027, 1, 1, 9, 0), 9, 0, ONCE, 20270101, friday);
        // The clock goes forward on 28 March 2027 and back on 31 October.
        check("summer time", at(2027, 3, 28, 7, 0), 7, 0, 127, 0, at(2027, 3, 27, 8, 0));
        check("winter time", at(2027, 10, 31, 7, 0), 7, 0, 127, 0, at(2027, 10, 30, 8, 0));
        check("year's end", at(2028, 1, 1, 7, 0), 7, 0, 127, 0, at(2027, 12, 31, 8, 0));
        if (AlarmTimes.dayOf(at(2027, 1, 31, 23, 59)) != 20270131) throw new AssertionError("dayOf");
        System.out.println("Alarm times: all passed");
    }
}
