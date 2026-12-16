import 'dart:async';
import 'dart:collection' show ListQueue;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/app_update.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/exception.dart';
import 'package:fl_clash/common/headers.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:fl_clash/common/release_version.dart';
import 'package:fl_clash/common/string.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' show join;

const updateSlowProxyWindow = Duration(seconds: 8);
const updateSlowProxyMinBytesPerSecond = 200 * 1024;
const updateSlowProxyCheckInterval = Duration(seconds: 1);
const updateDirectFallbackTimeout = Duration(seconds: 10);

class Request {
  static const _releasesPerPage = 100;
  static const _releasePages = 5;

  late final Dio dio;
  late final Dio _clashDio;

  /// Refuses an untrusted certificate even with the certificate check turned
  /// off, because what it fetches is installed, on Windows as administrator.
  @visibleForTesting
  late final Dio releaseDio;
  @visibleForTesting
  Duration slowProxyWindow = updateSlowProxyWindow;

  @visibleForTesting
  int slowProxyMinBytesPerSecond = updateSlowProxyMinBytesPerSecond;

  @visibleForTesting
  Duration slowProxyCheckInterval = updateSlowProxyCheckInterval;

  @visibleForTesting
  Duration directFallbackTimeout = updateDirectFallbackTimeout;

  String Function(Uri uri)? _proxyFor;
  String Function()? _userAgent;

  void attach({
    required String Function(Uri uri) proxyFor,
    required String Function() userAgent,
  }) {
    _proxyFor = proxyFor;
    _userAgent = userAgent;
  }

  Request() {
    dio = Dio(BaseOptions(headers: {'User-Agent': browserUa}));
    dio.httpClientAdapter = _OverridesAwareAdapter(_verifyingClient);
    _clashDio = Dio();
    _clashDio.httpClientAdapter = _OverridesAwareAdapter(() {
      final client = HttpClient();
      client.findProxy = (Uri uri) {
        if (_userAgent case final userAgent?) {
          client.userAgent = userAgent();
        }
        return _findProxy(uri);
      };
      return client;
    });
    releaseDio = Dio(BaseOptions(headers: {'User-Agent': browserUa}));
    releaseDio.httpClientAdapter = _OverridesAwareAdapter(_verifyingClient);
  }

  HttpClient _verifyingClient() => HttpClient()
    ..badCertificateCallback = ((_, _, _) => false)
    ..findProxy = _findProxy;

  String _findProxy(Uri uri) => _proxyFor?.call(uri) ?? 'DIRECT';

  Future<Response<T>> _download<T>(String url, ResponseType responseType) {
    final target = downloadTarget(url);
    final cancelToken = CancelToken();
    return _clashDio
        .getUri<T>(
          target.uri,
          options: Options(responseType: responseType, headers: target.headers),
          cancelToken: cancelToken,
          onReceiveProgress: (received, total) {
            if (received > maxSubscriptionDownloadBytes ||
                total > maxSubscriptionDownloadBytes) {
              cancelToken.cancel('response exceeds download size limit');
            }
          },
        )
        .timeout(
          downloadTimeoutDuration,
          onTimeout: () {
            cancelToken.cancel();
            throw DioException.receiveTimeout(
              timeout: downloadTimeoutDuration,
              requestOptions: RequestOptions(path: url),
            );
          },
        );
  }

  Future<Response<Uint8List>> getFileResponseForUrl(String url) async =>
      _download<Uint8List>(url, ResponseType.bytes);

  Future<Response<String>> getTextResponseForUrl(String url) async {
    try {
      return await _download<String>(url, ResponseType.plain);
    } catch (e) {
      commonPrint.log(
        'getTextResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  /// Null when this build is current; throws when GitHub cannot be asked.
  Future<Map<String, dynamic>?> checkForUpdate(
    UpdateChannel channel, {
    required String installedVersion,
  }) async {
    final release = await newestRelease(channel);
    final remote = ReleaseVersion.tryParse(release['tag_name'] as String);
    final installed = installedReleaseVersion(installedVersion);
    return remote != null && remote > installed ? release : null;
  }

  Future<Map<String, dynamic>> newestRelease(UpdateChannel channel) {
    return switch (channel) {
      UpdateChannel.stable => latestRelease(),
      UpdateChannel.pre => newestOfAllReleases(),
    };
  }

  /// `releases/latest` never names a prerelease, so this reads the list. The
  /// feed answers without the hourly API quota but carries no release body,
  /// and holds only GitHub's ten newest entries, so each can be probed.
  Future<Map<String, dynamic>> newestOfAllReleases() async {
    final apiUri = Uri.https('api.github.com', '/repos/$repository/releases');
    final proxyApiUri = proxyUpdateUri(apiUri);
    if (proxyApiUri != null) {
      try {
        return await _newestFromReleaseListApi(proxyApiUri);
      } on DioException catch (error) {
        commonPrint.log(
          'release list proxy API failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    try {
      return await _newestFromReleaseListApi(apiUri);
    } on DioException catch (error) {
      commonPrint.log(
        'release list API failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    final feedUri = Uri.https('github.com', '/$repository/releases.atom');
    final proxyFeedUri = proxyUpdateUri(feedUri);
    Response<String>? response;
    if (proxyFeedUri != null) {
      try {
        response = await dio.getUri<String>(
          proxyFeedUri,
          options: Options(responseType: ResponseType.plain),
        );
      } on DioException catch (error) {
        commonPrint.log(
          'release feed proxy failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    response ??= await dio.getUri<String>(
      feedUri,
      options: Options(responseType: ResponseType.plain),
    );
    for (final tag in _candidates(releaseTagsOfFeed(response.data ?? ''))) {
      if (await _hasChecksums(tag)) return {'tag_name': tag};
    }
    throw const FormatException('No release in the feed');
  }

  Future<Map<String, dynamic>> _newestFromReleaseListApi(Uri apiUri) async {
    for (var page = 1; page <= _releasePages; page++) {
      final response = await dio.getUri<List<dynamic>>(
        apiUri.replace(
          queryParameters: {'per_page': '$_releasesPerPage', 'page': '$page'},
        ),
        options: Options(responseType: ResponseType.json),
      );
      final listed = response.data!;
      final releases = {
        for (final release in listed)
          if (release case {'draft': false, 'tag_name': final String tag})
            tag: release as Map<String, dynamic>,
      };
      for (final tag in _candidates(releases.keys)) {
        if (releases[tag] case {
          'assets': final List<dynamic> assets,
        } when _namesChecksums(assets, tag)) {
          return releases[tag]!;
        }
      }
      if (listed.length < _releasesPerPage) {
        break;
      }
    }
    throw const FormatException('No release in the list');
  }

  Iterable<String> _candidates(Iterable<String> tags) =>
      releaseTagsNewestFirst(tags).where(namesReleaseFiles);

  bool _namesChecksums(List<dynamic> assets, String tag) {
    final name = updateChecksumsName(tag);
    return assets.any((asset) => asset is Map && asset['name'] == name);
  }

  /// The feed lists bare tags too, such as one whose release is still building.
  Future<bool> _hasChecksums(String tag) async {
    final checksums = updateChecksumsName(tag);
    final directUri = releaseAssetUri(tag, checksums);
    final proxyUri = proxyUpdateUri(directUri);
    var proxyNotFound = false;
    if (proxyUri != null) {
      try {
        await dio.headUri<void>(
          proxyUri,
          options: Options(
            headers: const {'X-No-Redirect': '1'},
            followRedirects: false,
            validateStatus: (status) => status != null && status < 400,
          ),
        );
        return true;
      } on DioException catch (error) {
        if (error.response?.statusCode == HttpStatus.notFound) {
          proxyNotFound = true;
        } else {
          commonPrint.log(
            'release checksum probe proxy failed: ${compactError(error)}',
            logLevel: LogLevel.warning,
          );
        }
      }
    }
    try {
      await dio.headUri<void>(
        directUri,
        options: Options(
          followRedirects: false,
          validateStatus: (status) => status != null && status < 400,
        ),
      );
      return true;
    } on DioException catch (error) {
      if (error.response?.statusCode == HttpStatus.notFound) return false;
      if (proxyNotFound && error.response == null) return false;
      rethrow;
    }
  }

  /// The release page redirect still answers once the hourly API quota is spent.
  Future<Map<String, dynamic>> latestRelease() async {
    final apiUri = Uri.https(
      'api.github.com',
      '/repos/$repository/releases/latest',
    );
    final redirectUri = Uri.https(
      'github.com',
      '/$repository/releases/latest',
    );
    final proxyApiUri = proxyUpdateUri(apiUri);
    if (proxyApiUri != null) {
      try {
        final response = await dio.getUri<Map<String, dynamic>>(
          proxyApiUri,
          options: Options(responseType: ResponseType.json),
        );
        if (response.data != null) return response.data!;
      } on DioException catch (error) {
        commonPrint.log(
          'latest release proxy API failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    final proxyRedirectUri = proxyUpdateUri(redirectUri);
    if (proxyRedirectUri != null) {
      try {
        return await _latestReleaseFromRedirect(
          proxyRedirectUri,
          headers: const {'X-No-Redirect': '1'},
        );
      } on Object catch (error) {
        commonPrint.log(
          'latest release proxy redirect failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    try {
      final response = await dio.getUri<Map<String, dynamic>>(
        apiUri,
        options: Options(responseType: ResponseType.json),
      );
      if (response.data != null) return response.data!;
    } on DioException catch (error) {
      commonPrint.log(
        'latest release API failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    return _latestReleaseFromRedirect(redirectUri);
  }

  Future<Map<String, dynamic>> _latestReleaseFromRedirect(
    Uri uri, {
    Map<String, Object?>? headers,
  }) async {
    final response = await dio.getUri<void>(
      uri,
      options: Options(
        headers: headers,
        followRedirects: false,
        validateStatus: (status) => status != null && status < 400,
      ),
    );
    final location = response.headers.firstValue(HttpHeaders.locationHeader);
    final segments = Uri.tryParse(location ?? '')?.pathSegments ?? const [];
    final tagIndex = segments.indexOf('tag') + 1;
    if (tagIndex == 0 || tagIndex >= segments.length) {
      throw FormatException('No release tag in the redirect', location);
    }
    return {'tag_name': segments[tagIndex]};
  }

  Future<String> downloadVerifiedRelease({
    required String tag,
    required String name,
    required String directory,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
  }) async {
    final checksums = updateChecksumsName(tag);
    final checksumsDirectUri = releaseAssetUri(tag, checksums);
    final checksumsProxyUri = proxyUpdateUri(checksumsDirectUri);
    final sums = await _withProxyFallback(
      proxy: checksumsProxyUri == null
          ? null
          : () => _releaseFile(
              checksums,
              () => releaseDio.getUri<String>(
                checksumsProxyUri,
                options: Options(responseType: ResponseType.plain),
                cancelToken: cancelToken,
              ),
            ),
      direct: () => _releaseFile(
        checksums,
        () => releaseDio.getUri<String>(
          checksumsDirectUri,
          options: Options(responseType: ResponseType.plain),
          cancelToken: cancelToken,
        ),
      ),
      cancelToken: cancelToken,
    );
    final expected = releaseChecksum(sums.data ?? '', name);
    if (expected == null) {
      throw ReleaseFileMissingException(name);
    }
    final path = join(directory, name);
    // Download via releaseDio on all platforms (including Android) instead of
    // Android's DownloadManager, which delegates to JobScheduler and stalls at
    // 0 B/s when the device hits thermal throttling (e.g. wireless charging).
    await _downloadReleaseAsset(
      tag: tag,
      name: name,
      path: path,
      onReceiveProgress: onReceiveProgress,
      cancelToken: cancelToken,
    );
    if (await fileSha256(path) != expected) {
      throw ReleaseNotVerifiedException(name);
    }
    return path;
  }

  Future<T> _withProxyFallback<T>({
    required Future<T> Function()? proxy,
    required Future<T> Function() direct,
    CancelToken? cancelToken,
  }) async {
    if (proxy == null) {
      return direct();
    }
    ReleaseFileMissingException? proxyMissing;
    try {
      return await proxy();
    } on ReleaseFileMissingException catch (error) {
      if (cancelToken?.isCancelled == true) rethrow;
      proxyMissing = error;
      commonPrint.log(
        'release proxy returned 404, falling back to GitHub: '
        '${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    } on Object catch (error) {
      if (cancelToken?.isCancelled == true) rethrow;
      commonPrint.log(
        'release proxy failed, falling back to GitHub: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    try {
      return await direct();
    } on DioException catch (error) {
      if (cancelToken?.isCancelled == true) rethrow;
      if (proxyMissing != null && error.response == null) {
        throw proxyMissing;
      }
      rethrow;
    }
  }

  Future<void> _downloadReleaseAsset({
    required String tag,
    required String name,
    required String path,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
  }) async {
    final directUri = releaseAssetUri(tag, name);
    final proxyUri = proxyUpdateUri(directUri);
    final existing = File(path);
    if (await existing.exists()) {
      await existing.delete();
    }
    if (proxyUri == null) {
      await _releaseFile(
        name,
        () => _downloadAssetAttempt(
          uri: directUri,
          name: name,
          path: path,
          resumeFrom: 0,
          onReceiveProgress: onReceiveProgress,
          cancelToken: cancelToken,
        ),
      );
      return;
    }

    ReleaseFileMissingException? proxyMissing;
    try {
      await _releaseFile(
        name,
        () => _downloadAssetAttempt(
          uri: proxyUri,
          name: name,
          path: path,
          resumeFrom: 0,
          onReceiveProgress: onReceiveProgress,
          cancelToken: cancelToken,
          monitorSlowProxy: true,
        ),
      );
      return;
    } on _SlowProxyException catch (slow) {
      if (cancelToken?.isCancelled == true) {
        throw _cancelException(cancelToken!, proxyUri);
      }
      final savedBytes = await _existingFileLength(path);
      commonPrint.log(
        'release proxy too slow (${slow.bytesPerSecond.round()} B/s), '
        'resuming from GitHub direct at $savedBytes bytes',
        logLevel: LogLevel.warning,
      );
      try {
        await _releaseFile(
          name,
          () => _downloadAssetAttempt(
            uri: directUri,
            name: name,
            path: path,
            resumeFrom: savedBytes,
            onReceiveProgress: onReceiveProgress,
            cancelToken: cancelToken,
            timeout: directFallbackTimeout,
          ),
        );
        return;
      } on Object catch (directError) {
        if (cancelToken?.isCancelled == true) {
          throw _cancelException(cancelToken!, directUri);
        }
        final resumeBytes = await _existingFileLength(path);
        commonPrint.log(
          'GitHub direct fallback failed (${compactError(directError)}), '
          'resuming via proxy without speed limit at $resumeBytes bytes',
          logLevel: LogLevel.warning,
        );
        await _releaseFile(
          name,
          () => _downloadAssetAttempt(
            uri: proxyUri,
            name: name,
            path: path,
            resumeFrom: resumeBytes,
            onReceiveProgress: onReceiveProgress,
            cancelToken: cancelToken,
          ),
        );
        return;
      }
    } on ReleaseFileMissingException catch (error) {
      if (cancelToken?.isCancelled == true) {
        throw _cancelException(cancelToken!, proxyUri);
      }
      proxyMissing = error;
      commonPrint.log(
        'release proxy returned 404, falling back to GitHub: '
        '${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    } on Object catch (error) {
      if (cancelToken?.isCancelled == true) {
        throw _cancelException(cancelToken!, proxyUri);
      }
      commonPrint.log(
        'release proxy download failed, falling back to GitHub: '
        '${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }

    final savedBytes = await _existingFileLength(path);
    try {
      await _releaseFile(
        name,
        () => _downloadAssetAttempt(
          uri: directUri,
          name: name,
          path: path,
          resumeFrom: savedBytes,
          onReceiveProgress: onReceiveProgress,
          cancelToken: cancelToken,
        ),
      );
    } on DioException catch (error) {
      if (cancelToken?.isCancelled == true) {
        throw _cancelException(cancelToken!, directUri);
      }
      if (proxyMissing != null && error.response == null) {
        throw proxyMissing;
      }
      rethrow;
    }
  }

  Future<int> _downloadAssetAttempt({
    required Uri uri,
    required String name,
    required String path,
    required int resumeFrom,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
    bool monitorSlowProxy = false,
    Duration? timeout,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw _cancelException(cancelToken!, uri);
    }

    final attemptCancel = CancelToken();
    var attemptActive = true;
    var completedNormally = false;
    Timer? speedTimer;
    Timer? stallTimer;
    ResponseBody? body;
    StreamSubscription<Uint8List>? subscription;
    RandomAccessFile? raf;
    void Function(DioException error)? onUserCancel;

    if (cancelToken != null) {
      unawaited(
        cancelToken.whenCancel.then((error) {
          if (!attemptActive) return;
          if (!attemptCancel.isCancelled) {
            attemptCancel.cancel(error);
          }
          onUserCancel?.call(error);
        }),
      );
    }

    try {
      final headers = <String, Object>{
        HttpHeaders.acceptEncodingHeader: 'identity',
        if (resumeFrom > 0) HttpHeaders.rangeHeader: 'bytes=$resumeFrom-',
      };
      final stopwatch = Stopwatch()..start();
      var requestFuture = releaseDio.getUri<ResponseBody>(
        uri,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
        ),
        cancelToken: attemptCancel,
      );
      if (monitorSlowProxy) {
        requestFuture = requestFuture.timeout(
          slowProxyWindow,
          onTimeout: () {
            if (!attemptCancel.isCancelled) {
              attemptCancel.cancel('slow proxy');
            }
            throw _SlowProxyException(
              savedBytes: resumeFrom,
              bytesPerSecond: 0,
            );
          },
        );
      } else if (timeout != null) {
        requestFuture = requestFuture.timeout(
          timeout,
          onTimeout: () {
            if (!attemptCancel.isCancelled) {
              attemptCancel.cancel('direct timeout');
            }
            throw DioException(
              requestOptions: RequestOptions(path: uri.toString()),
              type: DioExceptionType.connectionTimeout,
              message: 'Direct fallback timed out after ${timeout.inSeconds}s',
            );
          },
        );
      }

      final Response<ResponseBody> response;
      try {
        response = await requestFuture;
      } on DioException catch (error) {
        if (cancelToken?.isCancelled == true) {
          throw _cancelException(cancelToken!, uri);
        }
        if (resumeFrom > 0 &&
            error.response?.statusCode ==
                HttpStatus.requestedRangeNotSatisfiable) {
          final rangeTotal = _parseUnsatisfiableTotal(
            error.response?.headers.value(HttpHeaders.contentRangeHeader),
          );
          if (rangeTotal != null && rangeTotal == resumeFrom) {
            completedNormally = true;
            return resumeFrom;
          }
          return _downloadAssetAttempt(
            uri: uri,
            name: name,
            path: path,
            resumeFrom: 0,
            onReceiveProgress: onReceiveProgress,
            cancelToken: cancelToken,
            monitorSlowProxy: monitorSlowProxy,
            timeout: timeout,
          );
        }
        rethrow;
      }

      body = response.data;
      if (body == null) {
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          message: 'Empty response body for $name',
        );
      }

      final statusCode = response.statusCode ?? HttpStatus.ok;
      final contentLength = _parseContentLength(
        response.headers.value(HttpHeaders.contentLengthHeader),
      );
      var baseBytes = 0;
      var totalBytes = -1;
      var append = false;

      if (resumeFrom > 0 && statusCode == HttpStatus.partialContent) {
        final contentRangeHeader = response.headers.value(
          HttpHeaders.contentRangeHeader,
        );
        if (contentRangeHeader != null) {
          final parsed = _parseContentRange(contentRangeHeader);
          if (parsed == null || parsed.start != resumeFrom) {
            throw FormatException(
              'Unexpected Content-Range for $name: $contentRangeHeader',
            );
          }
          totalBytes =
              parsed.total ??
              (contentLength != null ? resumeFrom + contentLength : -1);
        } else {
          totalBytes = contentLength != null ? resumeFrom + contentLength : -1;
        }
        baseBytes = resumeFrom;
        append = true;
      } else {
        baseBytes = 0;
        totalBytes = contentLength ?? -1;
        append = false;
      }

      final file = File(path);
      await file.parent.create(recursive: true);
      final fileHandle = await file.open(
        mode: append ? FileMode.append : FileMode.write,
      );
      raf = fileHandle;

      var receivedInAttempt = 0;
      final speedWindow = monitorSlowProxy
          ? _RollingSpeedWindow(slowProxyWindow)
          : null;
      final completer = Completer<void>();

      void fail(Object error, [StackTrace? stackTrace]) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace ?? StackTrace.current);
        }
      }

      void resetStallTimer() {
        final stallTimeout = timeout;
        if (stallTimeout == null) return;
        stallTimer?.cancel();
        stallTimer = Timer(stallTimeout, () {
          if (completer.isCompleted) return;
          if (!attemptCancel.isCancelled) {
            attemptCancel.cancel('direct stall timeout');
          }
          fail(
            DioException.receiveTimeout(
              timeout: stallTimeout,
              requestOptions: response.requestOptions,
            ),
          );
        });
      }

      void checkSlowProxy() {
        if (speedWindow == null || completer.isCompleted) return;
        final bps = speedWindow.bytesPerSecond(stopwatch.elapsed);
        if (bps != null && bps < slowProxyMinBytesPerSecond) {
          if (!attemptCancel.isCancelled) {
            attemptCancel.cancel('slow proxy');
          }
          fail(
            _SlowProxyException(
              savedBytes: baseBytes + receivedInAttempt,
              bytesPerSecond: bps,
            ),
          );
        }
      }

      onUserCancel = (error) {
        if (!attemptCancel.isCancelled) {
          attemptCancel.cancel(error);
        }
        fail(error);
      };

      if (cancelToken?.isCancelled == true) {
        throw _cancelException(cancelToken!, uri);
      }

      if (monitorSlowProxy) {
        speedTimer = Timer.periodic(
          slowProxyCheckInterval,
          (_) => checkSlowProxy(),
        );
      }
      resetStallTimer();

      subscription = body.stream.listen(
        (chunk) {
          if (completer.isCompleted) return;
          try {
            if (chunk.isNotEmpty) {
              fileHandle.writeFromSync(chunk);
              receivedInAttempt += chunk.length;
              resetStallTimer();
              speedWindow?.add(stopwatch.elapsed, chunk.length);
              onReceiveProgress?.call(
                baseBytes + receivedInAttempt,
                totalBytes,
              );
            }
            checkSlowProxy();
          } catch (error, stackTrace) {
            fail(error, stackTrace);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          fail(error, stackTrace);
        },
        onDone: () {
          if (completer.isCompleted) return;
          if (contentLength != null && receivedInAttempt < contentLength) {
            fail(
              DioException(
                requestOptions: response.requestOptions,
                response: response,
                type: DioExceptionType.connectionError,
                message:
                    'Incomplete download for $name: '
                    '$receivedInAttempt/$contentLength bytes',
              ),
            );
            return;
          }
          completer.complete();
        },
        cancelOnError: true,
      );

      await completer.future;
      completedNormally = true;
      return baseBytes + receivedInAttempt;
    } finally {
      attemptActive = false;
      speedTimer?.cancel();
      stallTimer?.cancel();
      if (!completedNormally && !attemptCancel.isCancelled) {
        attemptCancel.cancel();
      }
      if (subscription != null) {
        try {
          await subscription.cancel();
        } catch (_) {}
      } else if (body != null && !completedNormally) {
        try {
          await body.stream.listen((_) {}, onError: (Object _) {}).cancel();
        } catch (_) {}
      }
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
    }
  }
}

final class _SlowProxyException implements Exception {
  const _SlowProxyException({
    required this.savedBytes,
    required this.bytesPerSecond,
  });

  final int savedBytes;
  final double bytesPerSecond;

  @override
  String toString() =>
      '_SlowProxyException(savedBytes: $savedBytes, '
      'bytesPerSecond: ${bytesPerSecond.round()})';
}

final class _RollingSpeedWindow {
  _RollingSpeedWindow(this.window);

  final Duration window;
  final ListQueue<({Duration at, int bytes})> _samples = ListQueue();
  int _windowBytes = 0;

  void add(Duration elapsed, int bytes) {
    if (bytes <= 0) return;
    _samples.addLast((at: elapsed, bytes: bytes));
    _windowBytes += bytes;
    _prune(elapsed);
  }

  void _prune(Duration elapsed) {
    final cutoff = elapsed - window;
    while (_samples.isNotEmpty && _samples.first.at < cutoff) {
      _windowBytes -= _samples.removeFirst().bytes;
    }
  }

  double? bytesPerSecond(Duration elapsed) {
    if (elapsed < window) return null;
    _prune(elapsed);
    final seconds = window.inMicroseconds / Duration.microsecondsPerSecond;
    if (seconds <= 0) return double.infinity;
    return _windowBytes / seconds;
  }
}

final _contentRangePattern = RegExp(
  r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
  caseSensitive: false,
);
final _unsatisfiableRangePattern = RegExp(
  r'^bytes\s+\*/(\d+)$',
  caseSensitive: false,
);

({int start, int end, int? total})? _parseContentRange(String header) {
  final match = _contentRangePattern.firstMatch(header.trim());
  if (match == null) return null;
  final start = int.tryParse(match[1]!);
  final end = int.tryParse(match[2]!);
  if (start == null || end == null || end < start) return null;
  final totalStr = match[3]!;
  final total = totalStr == '*' ? null : int.tryParse(totalStr);
  return (start: start, end: end, total: total);
}

int? _parseUnsatisfiableTotal(String? header) {
  if (header == null) return null;
  final match = _unsatisfiableRangePattern.firstMatch(header.trim());
  return match == null ? null : int.tryParse(match[1]!);
}

int? _parseContentLength(String? header) {
  if (header == null) return null;
  final value = int.tryParse(header.trim());
  if (value == null || value < 0) return null;
  return value;
}

Future<int> _existingFileLength(String path) async {
  final file = File(path);
  if (!await file.exists()) return 0;
  return file.length();
}

DioException _cancelException(CancelToken cancelToken, Uri uri) {
  return cancelToken.cancelError ??
      DioException.requestCancelled(
        requestOptions: RequestOptions(path: uri.toString()),
        reason: 'cancelled',
      );
}

// DownloadManager reports an HTTP failure by its status code.
Future<T> _releaseFile<T>(String name, Future<T> Function() fetch) async {
  try {
    return await fetch();
  } on DioException catch (error) {
    if (error.response?.statusCode == HttpStatus.notFound) {
      throw ReleaseFileMissingException(name);
    }
    rethrow;
  } on SystemDownloadException catch (error) {
    if (error.reason == HttpStatus.notFound) {
      throw ReleaseFileMissingException(name);
    }
    rethrow;
  }
}

final request = Request();

class _OverridesAwareAdapter implements HttpClientAdapter {
  _OverridesAwareAdapter([this._createHttpClient]);

  final HttpClient Function()? _createHttpClient;
  HttpOverrides? _overrides;
  IOHttpClientAdapter? _inner;
  var _closed = false;

  IOHttpClientAdapter _adapter() {
    final current = HttpOverrides.current;
    final existing = _inner;
    if (existing != null && identical(_overrides, current)) {
      return existing;
    }
    existing?.close();
    _overrides = current;
    return _inner = IOHttpClientAdapter(createHttpClient: _createHttpClient);
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    if (_closed) {
      throw StateError(
        "Can't establish connection after the adapter was closed.",
      );
    }
    return _adapter().fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    _inner?.close(force: force);
    _inner = null;
  }
}

final _feedLink = RegExp(r'<link\b[^>]*\bhref="([^"]+)"');

@visibleForTesting
Iterable<String> releaseTagsOfFeed(String feed) sync* {
  for (final match in _feedLink.allMatches(feed)) {
    final segments = Uri.tryParse(match[1]!)?.pathSegments ?? const [];
    final tagIndex = segments.indexOf('tag') + 1;
    if (tagIndex > 0 && tagIndex < segments.length) {
      yield segments[tagIndex];
    }
  }
}

const maxSubscriptionDownloadBytes = 128 * 1024 * 1024;

final class _DecompressionOverflow implements Exception {
  const _DecompressionOverflow();
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  void add(List<int> data) {
    if (_builder.length + data.length > maxBytes) {
      throw const _DecompressionOverflow();
    }
    _builder.add(data);
  }

  @override
  void close() {}
}

/// Some subscription servers send a gzip or zlib body without saying so in
/// Content-Encoding, which is the only signal dart:io decompresses on.
Uint8List decompressUnlabeled(Uint8List bytes) {
  final codec = switch (bytes) {
    [0x1f, 0x8b, ...] => gzip,
    [0x78, final flags, ...] when (0x78 << 8 | flags) % 31 == 0 => zlib,
    _ => null,
  };
  if (codec == null) {
    return bytes;
  }
  final sink = _BoundedBytesSink(maxSubscriptionDownloadBytes);
  try {
    codec.decoder.startChunkedConversion(sink)
      ..add(bytes)
      ..close();
    return sink.takeBytes();
  } on _DecompressionOverflow {
    throw const FormatException('Decompressed payload is too large');
  } on FormatException {
    return bytes;
  }
}

/// dart:io turns [Uri.userInfo] into Basic credentials still percent-encoded.
@visibleForTesting
({Uri uri, Map<String, Object> headers}) downloadTarget(String url) {
  final uri = url.webUri ?? Uri.parse(url);
  if (uri.userInfo.isEmpty) {
    return (uri: uri, headers: const {});
  }
  final credentials = uri.userInfo.split(':').map(_decodeUserInfo).join(':');
  return (
    uri: uri.replace(userInfo: ''),
    headers: {
      HttpHeaders.authorizationHeader:
          'Basic ${base64.encode(utf8.encode(credentials))}',
    },
  );
}

/// A stray `%` throws [ArgumentError]; a valid escape of bytes that are not
/// UTF-8, such as `%FF`, throws [FormatException].
String? _tryDecodeComponent(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
}

String _decodeUserInfo(String value) => _tryDecodeComponent(value) ?? value;

String? getFileNameForDisposition(String? disposition) {
  if (disposition == null) return null;
  final Map<String, String?> parameters;
  try {
    parameters = HeaderValue.parse(disposition).parameters;
  } on HttpException {
    return null;
  }
  final fileNamePointKey = parameters.keys.firstWhere(
    (key) => key == 'filename*',
    orElse: () => '',
  );
  if (fileNamePointKey.isNotEmpty) {
    final res = parameters[fileNamePointKey]?.split("''") ?? [];
    // RFC 6266 §3: a field that does not decode is ignored.
    final decoded = res.length >= 2 ? _tryDecodeComponent(res[1]) : null;
    if (decoded != null) {
      return decoded;
    }
  }
  final fileNameKey = parameters.keys.firstWhere(
    (key) => key == 'filename',
    orElse: () => '',
  );
  if (fileNameKey.isEmpty) return null;
  return parameters[fileNameKey];
}
