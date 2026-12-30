import 'dart:async';
import 'dart:io';

import 'package:file/local.dart';
import 'package:file/file.dart' as f;
import 'package:finamp/services/cover_cache.dart';
import 'package:finamp/services/cover_download.dart';
import 'package:finamp/services/renewable_client.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Folder implements FileSystem {
  _Folder(this.path);
  final String path;

  @override
  Future<f.File> createFile(String name) async => const LocalFileSystem().file("$path/$name");
}

// Plain tests, without the test binding: that answers every request by itself.
void main() {
  late ServerSocket server;
  late Directory folder;
  late RenewableClient connections;
  late CacheManager covers;

  /// What the server does with the request for each path; nothing at all when it's not here.
  final answers = <String, FutureOr<void> Function(Socket)>{};
  final asked = <String>[];
  final open = <Socket>{};

  void send(Socket socket, String body, {int status = 200, int? length}) => socket.write(
    "HTTP/1.1 $status OK\r\nContent-Type: image/webp\r\nContent-Length: ${length ?? body.length}\r\n\r\n$body",
  );
  String url(String path) => "http://127.0.0.1:${server.port}/$path";

  final silence = CoverDownload.silence, client = CoverDownload.client, pause = CutOffRetry.pause;

  setUp(() async {
    answers.clear();
    asked.clear();
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      open.add(socket);
      unawaited(socket.done.then((_) {}, onError: (_) {}));
      socket.listen(
        (data) {
          final path = String.fromCharCodes(data).split(" ")[1].substring(1);
          asked.add(path);
          answers[path]?.call(socket);
        },
        onError: (_) {},
        onDone: () {
          open.remove(socket);
          socket.destroy();
        },
      );
    });
    folder = await Directory.systemTemp.createTemp("finamp-cover-download-");
    connections = RenewableClient(HttpClient.new);
    CoverDownload.client = () => connections;
    CoverDownload.silence = const Duration(milliseconds: 300);
    CutOffRetry.pause = const Duration(milliseconds: 5);
    covers = CacheManager(
      Config("test", repo: NonStoringObjectProvider(), fileSystem: _Folder(folder.path), fileService: CoverDownload()),
    );
  });

  tearDown(() async {
    connections.close();
    for (final socket in open.toList()) {
      socket.destroy();
    }
    open.clear();
    await server.close();
    CoverDownload.silence = silence;
    CoverDownload.client = client;
    CutOffRetry.pause = pause;
    await folder.delete(recursive: true);
  });

  Future<void> onlyOneOpen() async {
    for (var i = 0; i < 100 && open.length > 1; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(open, hasLength(1), reason: "only the one that answered is kept, for the next cover");
  }

  test("covers that never get an answer don't keep the others waiting", () async {
    answers["cover"] = (socket) => send(socket, "image");
    // As many as the cache library fetches at once.
    final stuck = [
      for (var i = 0; i < 10; i++) expectLater(covers.downloadFile(url("silent$i")), throwsA(isA<TimeoutException>())),
    ];
    final file = await covers.downloadFile(url("cover")).timeout(const Duration(seconds: 5));
    expect(await file.file.readAsString(), "image");
    expect(file.file.basename, endsWith(".webp"), reason: "the answer's headers are passed on");
    await Future.wait(stuck);
    await onlyOneOpen();
  });

  test("nor do covers that stop halfway, and none of their connections stays busy", () async {
    answers["cover"] = (socket) => send(socket, "image");
    for (var i = 0; i < 10; i++) {
      answers["half$i"] = (socket) => send(socket, "ima", length: 100);
    }
    final stuck = [
      for (var i = 0; i < 10; i++) expectLater(covers.downloadFile(url("half$i")), throwsA(isA<TimeoutException>())),
    ];
    final file = await covers.downloadFile(url("cover")).timeout(const Duration(seconds: 5));
    expect(await file.file.readAsString(), "image");
    await Future.wait(stuck);
    await onlyOneOpen();
  });

  test("a slow cover that keeps coming is waited for", () async {
    answers["slow"] = (socket) async {
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n");
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        socket.write("$i");
        await socket.flush();
      }
    };
    expect(String.fromCharCodes(await CoverDownload.bytes(url("slow"))), "01234567");
  });

  test("covers go over a connection that's already there", () async {
    answers["a"] = answers["b"] = (socket) => send(socket, "image");
    expect((await connections.get(Uri.parse(url("a")))).body, "image");
    await covers.downloadFile(url("b"));
    expect(asked, ["a", "b"]);
    expect(open, hasLength(1));
  });

  test("a cover cut off before its answer is asked for once more", () async {
    var tries = 0;
    answers["cut"] = (socket) => ++tries == 1 ? socket.destroy() : send(socket, "image");
    expect(String.fromCharCodes(await CoverCache.fetch(url("cut"))), "image");
    expect(asked, ["cut", "cut"]);

    answers["gone"] = (socket) => socket.destroy();
    await expectLater(CoverDownload.bytes(url("gone")), throwsA(isA<http.ClientException>()));
    expect(asked.where((path) => path == "gone"), hasLength(2));
  });

  test("covers cut off together get new connections once", () async {
    var made = 0;
    connections = RenewableClient(() {
      made++;
      return HttpClient();
    });
    final tries = <String, int>{};
    for (var i = 0; i < 5; i++) {
      answers["cut$i"] = (socket) =>
          tries.update("cut$i", (n) => n + 1, ifAbsent: () => 1) == 1 ? socket.destroy() : send(socket, "image");
    }
    await Future.wait([for (var i = 0; i < 5; i++) CoverDownload.bytes(url("cut$i"))]);
    expect(asked, hasLength(10));
    expect(made, 2);
  });

  test("a refusal without an end doesn't keep its connection", () async {
    for (var i = 0; i < 3; i++) {
      answers["refused$i"] = (socket) => send(socket, "no", status: 404, length: 100);
      await expectLater(covers.downloadFile(url("refused$i")), throwsA(isA<HttpExceptionWithStatus>()));
      await expectLater(CoverDownload.bytes(url("refused$i")), throwsA(isA<HttpException>()));
    }
    answers["cover"] = (socket) => send(socket, "image");
    await covers.downloadFile(url("cover"));
    // Sooner than the time limit.
    CoverDownload.silence = const Duration(minutes: 1);
    await onlyOneOpen();
  });

  test("an answer that isn't a cover is an error, and not asked for again", () async {
    answers["missing"] = (socket) => send(socket, "no", status: 404);
    await expectLater(CoverDownload.bytes(url("missing")), throwsA(isA<HttpException>()));
    await expectLater(covers.downloadFile(url("missing")), throwsA(isA<HttpExceptionWithStatus>()));
    expect(asked, ["missing", "missing"]);
  });
}
