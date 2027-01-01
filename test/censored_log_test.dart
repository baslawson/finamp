import 'package:finamp/services/censored_log.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

void main() {
  test("a logged error is kept after its message", () {
    final record = LogRecord(Level.INFO, "Couldn't open the party on the server hub", "PartyService", "Timed out");
    expect(record.censoredMessage, endsWith("Couldn't open the party on the server hub: Timed out"));
  });

  test("an error the message already includes isn't repeated", () {
    final record = LogRecord(Level.SEVERE, "Player error: Source error", "Player", "Source error");
    expect(record.censoredMessage, endsWith(": Player error: Source error"));
  });

  test("a message without an error is unchanged", () {
    final record = LogRecord(Level.INFO, "Party mode on", "PartyService");
    expect(record.censoredMessage, endsWith(": Party mode on"));
  });

  test("keys of other services in an address aren't logged", () {
    final record = LogRecord(
      Level.WARNING,
      "Failed: uri=https://app.example/v2/events.json?apikey=SECRET1&city=Rome, https://ws.example/?method=x"
      "&api_key=SECRET2&api_sig=SECRET3&sk=SECRET4&format=json token=SECRET5",
      "ConcertService",
      "ClientException, uri=https://app.example/?ApiKey=SECRET6",
    );
    expect(record.censoredMessage, isNot(contains("SECRET")));
    expect(record.censoredMessage, contains("apikey=KEY&city=Rome, https://ws.example/?method=x&api_key=KEY"));
    expect(record.censoredMessage, contains("&format=json"));
  });
}
