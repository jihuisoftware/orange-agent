import 'package:flutter/material.dart';

import 'personal_account_panel.dart';
import 'personal_job_panel.dart';

/// Both readers keep their own credentials, but must never display one
/// person's job charges next to another person's balance.
class PersonalAccountArea extends StatefulWidget {
  const PersonalAccountArea({super.key, required this.handle});
  final String handle;
  @override
  State<PersonalAccountArea> createState() => PersonalAccountAreaState();
}

class PersonalAccountAreaState extends State<PersonalAccountArea> {
  final _funds = GlobalKey<PersonalAccountPanelState>();
  final _jobs = GlobalKey<PersonalJobPanelState>();

  void openScope(PersonalReadScope scope) =>
      _funds.currentState?.openScope(scope);
  void showRecovery() => _jobs.currentState?.showRecovery();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      PersonalAccountPanel(
        key: _funds,
        handle: widget.handle,
        otherIdentity: () => _jobs.currentState?.visibleIdentity,
      ),
      PersonalJobPanel(
        key: _jobs,
        handle: widget.handle,
        otherIdentity: () => _funds.currentState?.visibleIdentity,
      ),
    ],
  );
}
