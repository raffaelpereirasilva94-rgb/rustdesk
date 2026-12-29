import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'mr_news_data.dart';

const _maxDownload = 4 * 1024 * 1024;
const _maxThumbnail = 1024 * 1024;
const _maxSnapshot = 8 * 1024 * 1024;
const newsCacheLifetime = Duration(hours: 24);
const newsPhotoCount = 5;

class IllustratedStory {
  const IllustratedStory(this.story, this.photo);
  final TechStory story;
  final Uint8List photo;
}

class NewsPhotoSnapshot {
  NewsPhotoSnapshot(this.savedAt, List<IllustratedStory> stories)
      : stories = List.unmodifiable(stories);
  final DateTime savedAt;
  final List<IllustratedStory> stories;

  bool isFresh(DateTime now) =>
      !savedAt.isAfter(now) && now.difference(savedAt) <= newsCacheLifetime;
}

// A URL or HTTP 200 is not proof of a usable photo. Decode, check dimensions,
// shrink to the card's resolution and store a single static PNG frame.
Future<Uint8List?> normalizeNewsPhoto(Uint8List bytes, {bool cached = false}) async {
  if (bytes.isEmpty || bytes.length > _maxDownload) return null;
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final w = descriptor.width;
    final h = descriptor.height;
    if (w < (cached ? 15 : 120) || h < (cached ? 15 : 60) || w > 8000 || h > 8000 ||
        w * h > 24000000 || w > h * 8 || h > w * 8) return null;
    final longest = w > h ? w : h;
    final scale = longest > 480 ? 480 / longest : 1.0;
    codec = await descriptor.instantiateCodec(
      targetWidth: (w * scale).round(), targetHeight: (h * scale).round());
    image = (await codec.getNextFrame()).image;
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    if (png == null || png.lengthInBytes > _maxThumbnail) return null;
    return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

// Enforce HTTPS and the existing public-host URL policy on every hop.
// Cross-host redirects are rejected; the resolver may try another candidate.
Future<Uint8List?> downloadNewsPhoto(http.Client client, Uri candidate) async {
  var url = candidate;
  try {
    for (var hop = 0; hop <= 2; hop++) {
      if (!isPublicNewsUrl(url)) return null;
      final response = await client.send(http.Request('GET', url)
        ..followRedirects = false
        ..headers['Accept'] = 'image/avif,image/webp,image/png,image/jpeg,image/*')
          .timeout(const Duration(seconds: 6));
      if (const [301, 302, 303, 307, 308].contains(response.statusCode)) {
        await response.stream.listen((_) {}).cancel();
        final location = response.headers['location'];
        if (location == null) return null;
        final next = url.resolve(location);
        if (next.host != candidate.host || !isPublicNewsUrl(next)) return null;
        url = next;
        continue;
      }
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (response.statusCode != 200 || !type.startsWith('image/') ||
          type.startsWith('image/svg') ||
          (response.contentLength ?? 0) > _maxDownload) {
        await response.stream.listen((_) {}).cancel();
        return null;
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(const Duration(seconds: 5))) {
        if (bytes.length + chunk.length > _maxDownload) return null;
        bytes.add(chunk);
      }
      return normalizeNewsPhoto(bytes.takeBytes());
    }
  } catch (_) {
    // The next candidate or the next article can still succeed.
  }
  return null;
}

bool _validStory(TechStory story) =>
    isPublicNewsUrl(story.url) &&
    story.title.isNotEmpty && story.title.length <= 1024 &&
    story.publisher.isNotEmpty && story.publisher.length <= 256;

Future<IllustratedStory?> _verifyStory(
    TechStory story, http.Client Function() createClient) async {
  if (!_validStory(story)) return null;
  final client = createClient();
  Future<IllustratedStory?> resolve() async {
    final tried = <Uri>{};
    Future<IllustratedStory?> tryPhoto(Uri? uri) async {
      if (uri == null || !tried.add(uri)) return null;
      final photo = await downloadNewsPhoto(client, uri);
      return photo == null ? null : IllustratedStory(story, photo);
    }

    final primary = await tryPhoto(story.cover);
    if (primary != null) return primary;
    final alternatives = await readStoryImages(client, story, preferCover: false);
    for (final uri in alternatives.take(3)) {
      final result = await tryPhoto(uri);
      if (result != null) return result;
    }
    return null;
  }

  try {
    return await resolve().timeout(const Duration(seconds: 32));
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}

// Preserve feed order, but fill empty positions from later headlines.
// At most four concurrent resolutions, twenty candidates and five results.
Future<List<IllustratedStory>> selectIllustratedStories(
    List<TechStory> candidates, {http.Client Function()? createClient,
    bool Function()? isCancelled}) async {
  final makeClient = createClient ?? (() => http.Client());
  final result = <IllustratedStory>[];
  final seen = <Uri>{};
  final bounded = candidates.where((s) => seen.add(s.url)).take(20).toList();
  final elapsed = Stopwatch()..start();
  for (var i = 0; i < bounded.length && result.length < newsPhotoCount &&
      elapsed.elapsed < const Duration(seconds: 40) &&
      isCancelled?.call() != true; i += 4) {
    final group = await Future.wait(bounded.skip(i).take(4)
        .map((story) => _verifyStory(story, makeClient)));
    result.addAll(group.whereType<IllustratedStory>().take(newsPhotoCount - result.length));
  }
  return result;
}

Future<NewsPhotoSnapshot> refreshNewsPhotos(Uri feed, {
    http.Client Function()? createClient, bool Function()? isCancelled}) async {
  final makeClient = createClient ?? (() => http.Client());
  final client = makeClient();
  late final List<TechStory> candidates;
  try {
    candidates = await readTechFeed(client, feed, limit: 20);
  } finally {
    client.close();
  }
  final items = await selectIllustratedStories(candidates,
      createClient: makeClient, isCancelled: isCancelled);
  return NewsPhotoSnapshot(DateTime.now().toUtc(), items);
}

// Cache the headline, immutable click URL and its exact thumbnail together.
// No network paths are ever passed to the filesystem. Only the personal feed
// has a disk cache; new feeds must explicitly define a separate cache scope.
class NewsPhotoCache {
  NewsPhotoCache(this.file);
  final File file;

  static Future<NewsPhotoCache?> forFeed(Uri feed) async {
    if (feed != personalTechnologyFeed) return null;
    try {
      final root = await getApplicationSupportDirectory();
      return NewsPhotoCache(File(path.join(root.path, 'mrdesk-news', 'personal-v1.json')));
    } catch (_) {
      return null;
    }
  }

  Future<NewsPhotoSnapshot?> read(DateTime now) async {
    try {
      final length = await file.length();
      if (length <= 0 || length > _maxSnapshot) return null;
      final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (data['version'] != 1) return null;
      final saved = DateTime.parse(data['savedAt'] as String).toUtc();
      final snapshot = NewsPhotoSnapshot(saved, []);
      if (!snapshot.isFresh(now)) return null;
      final items = data['items'] as List;
      if (items.length > newsPhotoCount) return null;
      final stories = <IllustratedStory>[];
      final seen = <Uri>{};
      for (final item in items) {
        try {
          final story = TechStory(item['title'] as String, item['publisher'] as String,
              Uri.parse(item['url'] as String), null);
          if (!_validStory(story) || !seen.add(story.url)) continue;
          final encoded = item['photo'] as String;
          if (encoded.length > (_maxThumbnail * 4 ~/ 3 + 4)) continue;
          final photo = await normalizeNewsPhoto(base64Decode(encoded), cached: true);
          if (photo != null) stories.add(IllustratedStory(story, photo));
        } catch (_) {
          // Ignore individually corrupt entries, never the valid neighbours.
        }
      }
      return stories.isEmpty ? null : NewsPhotoSnapshot(saved, stories);
    } catch (_) {
      return null;
    }
  }

  Future<void> write(NewsPhotoSnapshot snapshot) async {
    if (snapshot.stories.isEmpty || snapshot.stories.length > newsPhotoCount) return;
    if (snapshot.stories.any((e) => !_validStory(e.story) ||
        e.photo.isEmpty || e.photo.length > _maxThumbnail)) return;
    final data = jsonEncode({
      'version': 1,
      'savedAt': snapshot.savedAt.toUtc().toIso8601String(),
      'items': [
        for (final entry in snapshot.stories) {
          'title': entry.story.title, 'publisher': entry.story.publisher,
          'url': entry.story.url.toString(), 'photo': base64Encode(entry.photo),
        },
      ],
    });
    if (utf8.encode(data).length > _maxSnapshot) return;
    File? temporary;
    try {
      await file.parent.create(recursive: true);
      final directory = await file.parent.createTemp('.news-');
      temporary = File(path.join(directory.path, 'snapshot.json'));
      await temporary.writeAsString(data, flush: true);
      await temporary.rename(file.path);
    } catch (_) {
      // A cache write failure must not remove the previous working snapshot.
    } finally {
      try { await temporary?.parent.delete(recursive: true); } catch (_) {}
    }
  }
}
