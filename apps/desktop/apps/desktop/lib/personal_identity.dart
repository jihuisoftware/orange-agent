/// Only compare identities from successful reads. This is a display rule;
/// authorization remains the responsibility of the server on every request.
typedef PersonalIdentity = ({String userId, String ownerId});

/// A local, revocable snapshot of just the unsent message. Never includes
/// workspace references, history, attachments, credentials or model output.
typedef PersonalDraft = ({String text, bool Function() current});

/// Explicit selection only. The original session must still be readable
/// before discovery, upload and spend. This object never leaves the UI.
typedef PersonalExcerpt = ({
  String text,
  int count,
  bool Function() current,
  Future<bool> Function() verify,
});

/// A choice in the local picker grants neither catalog nor upload access.
enum SharedTaskSource { friends, public }

typedef VisibleIdentity = PersonalIdentity? Function();

const accountConflict = '两个查询的账户不一致。请先清除另一面板的结果，或改用同一账户的授权。';

bool canDisplayPersonalRead(
  VisibleIdentity? other,
  String userId,
  String ownerId,
) {
  final current = other?.call();
  return current == null || current == (userId: userId, ownerId: ownerId);
}
