import 'package:anx_reader/models/book_note.dart';

/// Imported or synced data can have detached parents. Keep those posts visible.
class ThoughtThread {
  ThoughtThread(this.posts) {
    for (final n in posts) {
      if (n.thoughtId case final id?) _posts[(n.cfi, id)] = n;
    }
    for (final n in posts) {
      if (n.replyTo == null) continue;
      final parent = _posts[(n.cfi, n.replyTo!)];
      if (parent == null || parent == n) continue;
      _parent[n] = parent;
      (_children[parent] ??= []).add(n);
    }
  }
  final List<BookNote> posts;
  final _posts = <(String, String), BookNote>{};
  final _parent = <BookNote, BookNote>{};
  final _children = <BookNote, List<BookNote>>{};

  List<BookNote> branch(BookNote post) {
    final seen = <BookNote>{};
    final stack = [post];
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      if (seen.add(current))
        stack.addAll(_children[current]?.reversed ?? const []);
    }
    return seen.toList();
  }

  List<BookNote> ancestors(BookNote post) {
    final seen = <BookNote>{};
    BookNote? current = post;
    while (current != null && seen.add(current)) {
      current = _parent[current];
    }
    return seen.toList().reversed.toList();
  }

  List<({BookNote post, int depth, int floor})> visible(Set<String> collapsed) {
    final result = <({BookNote post, int depth, int floor})>[];
    final seen = <BookNote>{};
    int floor = 0;
    for (final root in [
      ...posts.where((n) => !_parent.containsKey(n)),
      ...posts
    ]) {
      if (seen.contains(root)) continue;
      floor++;
      final stack = [(root, 0)];
      while (stack.isNotEmpty) {
        final (post, depth) = stack.removeLast();
        if (!seen.add(post)) continue;
        result.add((post: post, depth: depth, floor: floor));
        if (collapsed.contains(post.thoughtId)) {
          seen.addAll(branch(post));
        } else {
          for (final child in _children[post]?.reversed ?? const <BookNote>[]) {
            stack.add((child, depth + 1));
          }
        }
      }
    }
    return result;
  }
}
