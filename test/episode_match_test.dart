import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/models/vod_item.dart';
import 'package:only_yingshi/ui/widgets/episode_picker_widgets.dart';

PlayEpisode ep(String name) =>
    PlayEpisode(name: name, url: 'https://example.invalid/$name');

void main() {
  group('matchEpisodeIndex (switch route keeps current episode)', () {
    test('matches by episode number despite extras shifting indices', () {
      final from = [for (var i = 1; i <= 10; i++) ep('第$i集')];
      final to = [ep('预告'), ep('花絮'), for (var i = 1; i <= 10; i++) ep('EP$i')];
      expect(
        EpisodePickerHelper.matchEpisodeIndex(
          from: from,
          to: to,
          currentIndex: 4,
        ),
        6,
      );
    });

    test('matches SxxEyy filename against Chinese label', () {
      final from = [ep('Show.S01E05.2160p.mkv'), ep('Show.S01E06.2160p.mkv')];
      final to = [ep('第5集'), ep('第6集')];
      expect(
        EpisodePickerHelper.matchEpisodeIndex(
          from: from,
          to: to,
          currentIndex: 1,
        ),
        1,
      );
    });

    test('reversed route still lands on same episode', () {
      final from = [for (var i = 1; i <= 5; i++) ep('第$i集')];
      final to = [for (var i = 5; i >= 1; i--) ep('第$i集')];
      expect(
        EpisodePickerHelper.matchEpisodeIndex(
          from: from,
          to: to,
          currentIndex: 1,
        ),
        3,
      );
    });

    test('falls back to clamped index when no marker matches', () {
      final from = [ep('正片'), ep('续集')];
      final to = [ep('上集')];
      expect(
        EpisodePickerHelper.matchEpisodeIndex(
          from: from,
          to: to,
          currentIndex: 1,
        ),
        0,
      );
    });
  });
}
