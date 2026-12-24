import 'package:flutter/material.dart';

import 'personal_account_panel.dart';
import 'personal_identity.dart';
import 'personal_job_panel.dart';

import 'personal_supply_panel.dart';
import 'personal_order_panel.dart';
import 'personal_checkout_panel.dart';
import 'personal_wallet_panel.dart';
import 'personal_media_panel.dart';
import 'worker_drain.dart';

/// Independent readers keep their credentials separate. Never show one
/// person's job charges next to another person's balance.
class PersonalAccountArea extends StatefulWidget {
  const PersonalAccountArea({
    super.key,
    required this.handle,
    this.workbenchDraft,
    this.workbenchExcerpt,
  });
  final PersonalDraft? Function()? workbenchDraft;
  final PersonalExcerpt? Function()? workbenchExcerpt;
  final String handle;
  @override
  State<PersonalAccountArea> createState() => PersonalAccountAreaState();
}

class PersonalAccountAreaState extends State<PersonalAccountArea> {
  final _funds = GlobalKey<PersonalAccountPanelState>();
  final _supply = GlobalKey<PersonalSupplyPanelState>();
  final _activity = GlobalKey<PersonalWalletPanelState>();
  final _checkout = GlobalKey<PersonalCheckoutPanelState>();
  final _orders = GlobalKey<PersonalOrderPanelState>();
  final _media = GlobalKey<PersonalMediaPanelState>();
  final _jobs = GlobalKey<PersonalJobPanelState>();

  void openScope(PersonalReadScope scope) =>
      _funds.currentState?.openScope(scope);
  void showActivity() => _activity.currentState?.showActivity();
  void showCheckout() => _checkout.currentState?.showCheckout();
  void showSharedOrder(SharedTaskSource source, {bool codex = false}) =>
      _orders.currentState?.showOrder(source: source, codex: codex);
  void showOrder() => _orders.currentState?.showOrder();
  bool get orderInUse => _orders.currentState?.hasSession ?? false;
  PersonalIdentity? get visibleIdentity =>
      _orders.currentState?.visibleIdentity ??
      _media.currentState?.visibleIdentity ??
      _activity.currentState?.visibleIdentity ??
      _funds.currentState?.visibleIdentity ??
      _checkout.currentState?.visibleIdentity ??
      _jobs.currentState?.visibleIdentity ??
      _supply.currentState?.visibleIdentity;
  WorkerDrain get drain =>
      _supply.currentState?.drain ?? WorkerDrain.unverified;
  void showSupply() => _supply.currentState?.showSupply();
  void showRecovery() => _jobs.currentState?.showRecovery();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      PersonalAccountPanel(
        key: _funds,
        showStatement: showSupply,
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _activity.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalWalletPanel(
        key: _activity,
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalCheckoutPanel(
        key: _checkout,
        onOrders: () => showSharedOrder(SharedTaskSource.public),
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _activity.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalMediaPanel(
        key: _media,
        handle: widget.handle,
        otherIdentity: () =>
            _activity.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalOrderPanel(
        key: _orders,
        workbenchDraft: widget.workbenchDraft,
        workbenchExcerpt: widget.workbenchExcerpt,
        onCheckout: showCheckout,
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _activity.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalJobPanel(
        key: _jobs,
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _activity.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity ??
            _supply.currentState?.visibleIdentity,
      ),
      PersonalSupplyPanel(
        key: _supply,
        handle: widget.handle,
        otherIdentity: () =>
            _media.currentState?.visibleIdentity ??
            _activity.currentState?.visibleIdentity ??
            _checkout.currentState?.visibleIdentity ??
            _orders.currentState?.visibleIdentity ??
            _jobs.currentState?.visibleIdentity ??
            _funds.currentState?.visibleIdentity,
      ),
    ],
  );
}
