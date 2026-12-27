import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/ui/home_screen.dart';

void main() {
  testWidgets('Firefox-style home screen renders shortcuts and submits search',
      (tester) async {
    final controller = TextEditingController();
    String? opened;
    var bookmarksOpened = false;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HomeScreen(
          searchController: controller,
          onSearch: (q) => opened = 'search:$q',
          onOpenUrl: (url) => opened = 'url:$url',
          onOpenBookmarks: () => bookmarksOpened = true,
          onOpenHistory: () {},
          onOpenTabs: () {},
          onOpenDrm: () {},
          bookmarks: const [
            {'url': 'https://example.org/docs', 'title': 'Example Docs'},
          ],
          history: const [
            {'url': 'https://example.org/posts', 'title': 'Example Post'},
          ],
          incognito: false,
        ),
      ),
    ));

    expect(find.text('Rust Browser'), findsWidgets);
    expect(find.text('Shortcuts'), findsOneWidget);
    expect(find.text('YouTube'), findsOneWidget);
    expect(find.text('Example Docs'), findsWidgets);
    expect(find.text('Example Post'), findsOneWidget);

    await tester.tap(find.text('Bookmarks').first);
    expect(bookmarksOpened, isTrue);

    await tester.enterText(find.byType(TextField), 'rust browser');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    expect(opened, 'search:rust browser');

    await tester.tap(find.text('Example Docs').first);
    expect(opened, 'url:https://example.org/docs');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HomeScreen(
          searchController: controller,
          onSearch: (_) {},
          onOpenUrl: (_) {},
          onOpenBookmarks: () {},
          onOpenHistory: () {},
          onOpenTabs: () {},
          onOpenDrm: () {},
          bookmarks: const [],
          history: const [],
          incognito: true,
        ),
      ),
    ));
    expect(find.text('Private browsing'), findsOneWidget);
    expect(find.text('YouTube'), findsOneWidget);
    expect(find.text('Example Docs'), findsNothing);
  });
}
