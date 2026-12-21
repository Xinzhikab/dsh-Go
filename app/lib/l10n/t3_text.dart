import 'package:flutter/widgets.dart';
import 'l10n.dart';

class T3Text {
  T3Text(BuildContext context) : _l10n = context.l10n;
  final L10n _l10n;
  String get environments => _l10n.t3Environments;
  String get add => _l10n.t3Add;
  String get title => _l10n.t3Title;
  String get address => _l10n.t3Address;
  String get credential => _l10n.t3Credential;
  String get connect => _l10n.t3Connect;
  String get pairingHelp => _l10n.t3PairingHelp;
  String get cloudUnsupported => _l10n.t3CloudUnsupported;
  String get allowHttp => _l10n.t3AllowHttp;
  String get httpWarning => _l10n.t3HttpWarning;
  String get invalid => _l10n.t3Invalid;
  String get failure => _l10n.t3Failure;
  String get projects => _l10n.t3Projects;
  String get noThreads => _l10n.t3NoThreads;
  String get chooseThread => _l10n.t3ChooseThread;
  String get reconnect => _l10n.t3Reconnect;
  String phase(String phase) => switch (phase) {
    'live' => _l10n.t3Live,
    'disconnected' => _l10n.t3Disconnected,
    _ => _l10n.t3Connecting,
  };
  String get history => _l10n.t3History;
  String get send => _l10n.t3Send;
  String get stop => _l10n.t3Stop;
  String get composer => _l10n.t3Composer;
  String get readOnly => _l10n.t3ReadOnly;
  String get unknown => _l10n.t3Unknown;
  String get checked => _l10n.t3Checked;
  String get approval => _l10n.t3Approval;
  String get unsupportedRequest => _l10n.t3UnsupportedRequest;
  String get remove => _l10n.t3Remove;
  String get removeHelp => _l10n.t3RemoveHelp;
  String get cancel => _l10n.commonCancel;
  String get archive => _l10n.t3Archive;
  String get you => _l10n.t3You;
  String get waiting => _l10n.t3Waiting;
  String get settings => _l10n.t3Settings;
  String get nativeThreads => _l10n.t3NativeThreads;
  String get connectCloud => _l10n.t3ConnectCloud;
  String get cloudLogin => _l10n.t3CloudLogin;
  String get cloudLoginHelp => _l10n.t3CloudLoginHelp;
  String get cloudUserCode => _l10n.t3CloudUserCode;
  String get cloudOpenBrowser => _l10n.t3CloudOpenBrowser;
  String get cloudCancel => _l10n.t3CloudCancel;
  String get cloudSigningIn => _l10n.t3CloudSigningIn;
  String get cloudSignedIn => _l10n.t3CloudSignedIn;
  String get cloudSignOut => _l10n.t3CloudSignOut;
  String get cloudEnvironments => _l10n.t3CloudEnvironments;
  String get cloudConnect => _l10n.t3CloudConnect;
  String get cloudUnknownStatus => _l10n.t3CloudUnknownStatus;
  String cloudStatus(String status) => switch (status) {
    'online' || 'live' || 'ready' => _l10n.t3CloudOnline,
    'offline' || 'disconnected' => _l10n.t3CloudOffline,
    _ => cloudUnknownStatus,
  };
}
