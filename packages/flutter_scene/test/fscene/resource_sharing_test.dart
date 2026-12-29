// Covers ResourceRealizer.sharing: two compositions of one prefab realize each
// resource once. Unlit materials need no GPU to realize.

import 'package:flutter_test/flutter_test.dart';
import 'package:scene/scene.dart';
import 'package:scene3d/src/fscene/realize/resource_origin.dart';
import 'package:scene3d/src/fscene/realize/resource_realizer.dart';

void main() {
  test('shares what either realizer has built, and what it builds later', () {
    final ids = [for (var i = 0; i < 3; i++) LocalId(1, i)];
    SceneDocument composition() {
      final document = SceneDocument();
      for (final id in ids) {
        document.addResource(MaterialResource(id, type: 'unlit'));
      }
      return document;
    }

    final first = ResourceRealizer(composition());
    final before = first.material(ids[0]);
    final second = ResourceRealizer.sharing(first, composition());

    expect(second.material(ids[0]), same(before));
    expect(second.material(ids[1]), same(first.material(ids[1])));
    expect(first.material(ids[2]), same(second.material(ids[2])));

    // The origin is the document of whichever built it.
    expect(resourceOrigin(before)!.document, same(first.document));
    expect(
      resourceOrigin(second.material(ids[1]))!.document,
      same(second.document),
    );
    expect(second.bundle, same(first.bundle));
  });
}
