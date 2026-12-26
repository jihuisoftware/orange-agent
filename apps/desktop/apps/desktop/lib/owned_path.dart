import 'src/rust/api/owned_node.dart';
import 'src/rust/api/studio.dart' show StudioModelOption;

/// A local snapshot of an approved policy. Adaptive direct/relay migrations
/// stay within this snapshot. A manual switch changes the revision digest.
class OwnedPath {
  const OwnedPath._(this.label, this.review);
  static const lan = OwnedPath._('局域网', null);
  final String label;
  final String? review;

  static bool _valid(String? value) =>
      value != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  static OwnedPath? fromOption(StudioModelOption option) {
    if (option.device == null || option.availability == 'link_pending') {
      return null;
    }
    final label = option.pathLabel;
    if (option.networkReview == null) {
      return label == null || label == lan.label ? lan : null;
    }
    if (!_valid(option.networkReview) ||
        label == null ||
        label == lan.label ||
        label.trim().isEmpty) {
      return null;
    }
    return OwnedPath._(label, option.networkReview);
  }

  static OwnedPath? fromLink(String peer, NetworkLink? link) {
    if (link == null) return lan;
    if (link.peer != peer) return null;
    if (const {'requesting', 'pending', 'offered'}.contains(link.state)) {
      return lan;
    }
    if (link.state != 'active' ||
        !_valid(link.reviewDigest) ||
        link.relay?.isNotEmpty != true) {
      return null;
    }
    if (link.directActive) {
      if (link.directNode?.isNotEmpty != true || link.adaptiveNode != null) {
        return null;
      }
      return OwnedPath._('私网直连 · ${link.directNode}', link.reviewDigest);
    }
    final mode = link.adaptiveNode == null ? '指定中继' : '自动直连或指定中继';
    return OwnedPath._('$mode · ${link.relay}', link.reviewDigest);
  }

  bool accepts(OwnedReview preview) =>
      preview.networkReview == review && preview.pathLabel == label;
}

extension OwnedReviewLocation on OwnedReview {
  String get destination {
    final label = pathLabel;
    if (label == null) return endpoint;
    if (networkReview == null) return '$label · $endpoint';
    return '$label\n配对地址 $endpoint';
  }
}
