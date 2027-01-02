import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../chat/model_picker.dart';
import '../toast.dart';
import 'buddy_color.dart';

/// Create or configure a Buddy on a specific daemon.
///
/// Mirrors the daemon settings pages: pick harness, model (with on-demand
/// probing for ACP providers), thinking level, persona, heartbeat cadence
/// (`0` or `>= 60` min), idle/context rotation thresholds, quiet hours, and
/// watcher script approval policy.
class BuddyConfigPage extends StatefulWidget {
  const BuddyConfigPage({
    super.key,
    required this.daemonId,
    this.existing,
  });

  final String daemonId;
  final Buddy? existing;

  @override
  State<BuddyConfigPage> createState() => _BuddyConfigPageState();
}

class _BuddyConfigPageState extends State<BuddyConfigPage> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  late final TextEditingController _nameController;
  late final TextEditingController _personaController;
  late final TextEditingController _customModelController;
  late final TextEditingController _subModelController;
  late final TextEditingController _subThinkingController;
  late final TextEditingController _voiceNameController;
  late final TextEditingController _heartbeatController;
  late final TextEditingController _idleController;
  late final TextEditingController _maxTokensController;
  late final TextEditingController _maxTurnsController;
  late final TextEditingController _quietStartController;
  late final TextEditingController _quietEndController;

  List<ProviderInfo> _providers = const <ProviderInfo>[];
  bool _loadingProviders = true;
  bool _saving = false;
  bool _probing = false;
  bool _deleting = false;
  String? _loadError;

  String? _providerId;
  String? _color;
  String? _model;
  List<String> _advertisedModels = const <String>[];
  String? _thinkingLevel;
  List<String> _advertisedThinkingLevels = const <String>[];
  String? _subSessionProviderId;
  String? _subSessionModel;
  String? _voiceModel;
  bool _heartbeatEnabled = true;
  bool _quietHoursEnabled = false;
  bool _autoApproveWatchers = false;
  bool _paused = false;

  @override
  void initState() {
    super.initState();
    final Buddy? b = widget.existing;
    _nameController = TextEditingController(text: b?.name ?? '');
    _personaController = TextEditingController(text: b?.persona ?? '');
    _color = b?.color;
    _providerId = b?.providerId;
    _model = b?.model;
    _advertisedModels = b?.models ?? const <String>[];
    _customModelController = TextEditingController(text: b?.model ?? '');
    _thinkingLevel = b?.thinkingLevel;
    _advertisedThinkingLevels = b?.thinkingLevels ?? const <String>[];
    _subSessionProviderId = b?.subSessionProviderId;
    _subSessionModel = b?.subSessionModel;
    _subModelController = TextEditingController(
      text: b?.subSessionModel ?? '',
    );
    _subThinkingController = TextEditingController(
      text: b?.subSessionThinkingLevel ?? '',
    );
    _voiceModel = b?.voiceModel;
    _voiceNameController = TextEditingController(text: b?.voiceName ?? '');
    final int hb = b?.heartbeatMinutes ?? kDefaultBuddyHeartbeatMinutes;
    _heartbeatEnabled = hb > 0;
    _heartbeatController = TextEditingController(
      text: (hb > 0 ? hb : kDefaultBuddyHeartbeatMinutes).toString(),
    );
    _idleController = TextEditingController(
      text: (b?.sessionIdleMinutes ?? kDefaultBuddySessionIdleMinutes)
          .toString(),
    );
    _maxTokensController = TextEditingController(
      text: (b?.maxContextTokens ?? kDefaultBuddyMaxContextTokens).toString(),
    );
    _maxTurnsController = TextEditingController(
      text: (b?.maxSessionTurns ?? kDefaultBuddyMaxSessionTurns).toString(),
    );
    _quietHoursEnabled =
        b?.quietHoursStart != null && b?.quietHoursEnd != null;
    _quietStartController = TextEditingController(
      text: b?.quietHoursStart ?? '23:00',
    );
    _quietEndController = TextEditingController(
      text: b?.quietHoursEnd ?? '08:00',
    );
    _autoApproveWatchers = b?.autoApproveWatchers ?? false;
    _paused = b?.paused ?? false;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadingProviders && _providers.isEmpty && _loadError == null) {
      _loadProviders();
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _personaController.dispose();
    _customModelController.dispose();
    _subModelController.dispose();
    _subThinkingController.dispose();
    _voiceNameController.dispose();
    _heartbeatController.dispose();
    _idleController.dispose();
    _maxTokensController.dispose();
    _maxTurnsController.dispose();
    _quietStartController.dispose();
    _quietEndController.dispose();
    super.dispose();
  }

  Future<void> _loadProviders() async {
    try {
      final AppData data = AppScope.of(context);
      final DaemonInfo info = await data.clientFor(widget.daemonId).info();
      if (!mounted) return;
      setState(() {
        _providers = info.providers;
        _loadingProviders = false;
        if (_providerId == null && info.providers.isNotEmpty) {
          final ProviderInfo preferred = info.providers.firstWhere(
            (ProviderInfo p) => p.available,
            orElse: () => info.providers.first,
          );
          _providerId = preferred.id;
          _advertisedModels = preferred.models;
        } else if (_providerId != null && _advertisedModels.isEmpty) {
          final ProviderInfo? match = info.providers
              .where((ProviderInfo p) => p.id == _providerId)
              .firstOrNull;
          if (match != null && match.models.isNotEmpty) {
            _advertisedModels = match.models;
          }
        }
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingProviders = false;
        _loadError = error.toString();
      });
    }
  }

  static bool _isProviderQualified(String? providerId) =>
      providerId == 'ante' || providerId == 'freehand';

  static List<String> _mergeModels({
    required String? providerId,
    required List<String> advertised,
    required List<String> catalog,
    required String? current,
  }) {
    final bool qualified = _isProviderQualified(providerId);
    final Set<String> catalogProviders = qualified
        ? <String>{
            for (final String m in catalog)
              if (m.contains('/')) m.substring(0, m.indexOf('/')),
          }
        : const <String>{};
    final bool catalogHasQualified = catalogProviders.isNotEmpty;
    bool isQualifiedCandidate(String m) {
      final int slash = m.indexOf('/');
      if (slash <= 0) return false;
      if (providerId == 'freehand' && catalogHasQualified) {
        return catalogProviders.contains(m.substring(0, slash));
      }
      return true;
    }

    final Set<String> out = <String>{};
    for (final String m in advertised) {
      // Drop stale legacy unqualified entries (e.g. pre-multi-connection
      // Freehand models like `grok-4.7` or `openai/gpt-6.3-astra`) once
      // connection-qualified catalog entries are available.
      if (catalogHasQualified && !isQualifiedCandidate(m)) continue;
      out.add(m);
    }
    out.addAll(catalog);
    if (current != null &&
        current.isNotEmpty &&
        (!catalogHasQualified || isQualifiedCandidate(current))) {
      out.add(current);
    }
    return out.toList(growable: false);
  }

  List<String> get _selectableModels {
    final ProviderInfo? provider = _providers
        .where((ProviderInfo p) => p.id == _providerId)
        .firstOrNull;
    return _mergeModels(
      providerId: _providerId,
      advertised: _advertisedModels,
      catalog: provider?.models ?? const <String>[],
      current: _model,
    );
  }

  List<String> get _selectableSubModels {
    final String? targetProviderId = _subSessionProviderId ?? _providerId;
    final ProviderInfo? provider = _providers
        .where((ProviderInfo p) => p.id == targetProviderId)
        .firstOrNull;
    return _mergeModels(
      providerId: targetProviderId,
      advertised: targetProviderId == _providerId
          ? _advertisedModels
          : const <String>[],
      catalog: provider?.models ?? const <String>[],
      current: _subSessionModel,
    );
  }

  Future<void> _probeModels() async {
    final Buddy? existing = widget.existing;
    if (existing == null || _probing) return;
    if (_providerId != existing.providerId) {
      await _loadProviders();
      if (!mounted) return;
      showToast(
        context,
        'Refreshed catalog; save to probe the selected harness',
      );
      return;
    }
    setState(() => _probing = true);
    try {
      final Buddy refreshed = await AppScope.of(
        context,
      ).buddies.probeModels(widget.daemonId, existing.id);
      if (!mounted) return;
      setState(() {
        _advertisedModels = refreshed.models;
        _advertisedThinkingLevels = refreshed.thinkingLevels;
        if (_model == null) {
          _model = refreshed.model;
        } else if (refreshed.model != null &&
            refreshed.model!.endsWith('/$_model')) {
          _model = refreshed.model;
        }
        if (_model != null) _customModelController.text = _model!;
        if (_thinkingLevel == null ||
            (_advertisedThinkingLevels.isNotEmpty &&
                !_advertisedThinkingLevels.contains(_thinkingLevel))) {
          _thinkingLevel = refreshed.thinkingLevel;
        }
      });
      showToast(context, 'Loaded provider options', tone: ToastTone.success);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Probe failed: $error', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    final String? providerId = _providerId;
    if (providerId == null || providerId.isEmpty) {
      showToast(context, 'Pick a harness first', tone: ToastTone.error);
      return;
    }

    final int heartbeatMinutes = _heartbeatEnabled
        ? int.parse(_heartbeatController.text.trim())
        : 0;
    final int idleMinutes = int.parse(_idleController.text.trim());
    final int maxTokens = int.parse(_maxTokensController.text.trim());
    final int maxTurns = int.parse(_maxTurnsController.text.trim());
    final String? effectiveModel = _selectableModels.isNotEmpty
        ? _model
        : (_customModelController.text.trim().isEmpty
              ? null
              : _customModelController.text.trim());
    final String? effectiveSubModel = _selectableSubModels.isNotEmpty
        ? _subSessionModel
        : (_subModelController.text.trim().isEmpty
              ? null
              : _subModelController.text.trim());
    final String? effectiveSubThinking =
        _subThinkingController.text.trim().isEmpty
        ? null
        : _subThinkingController.text.trim();
    final String? effectiveVoiceName =
        _voiceNameController.text.trim().isEmpty
        ? null
        : _voiceNameController.text.trim();
    final String? quietStart = _quietHoursEnabled
        ? _quietStartController.text.trim()
        : null;
    final String? quietEnd = _quietHoursEnabled
        ? _quietEndController.text.trim()
        : null;

    setState(() => _saving = true);
    try {
      final AppData data = AppScope.of(context);
      final Buddy result;
      if (widget.existing == null) {
        result = await data.buddies.createBuddy(
          widget.daemonId,
          name: _nameController.text.trim(),
          persona: _personaController.text.trim(),
          color: _color,
          providerId: providerId,
          model: effectiveModel,
          thinkingLevel: _thinkingLevel,
          subSessionProviderId: _subSessionProviderId,
          subSessionModel: effectiveSubModel,
          subSessionThinkingLevel: effectiveSubThinking,
          voiceModel: _voiceModel,
          voiceName: effectiveVoiceName,
          heartbeatMinutes: heartbeatMinutes,
          sessionIdleMinutes: idleMinutes,
          maxContextTokens: maxTokens,
          maxSessionTurns: maxTurns,
          quietHoursStart: quietStart,
          quietHoursEnd: quietEnd,
          autoApproveWatchers: _autoApproveWatchers,
        );
      } else {
        result = await data.buddies.updateBuddy(
          widget.daemonId,
          widget.existing!.id,
          name: _nameController.text.trim(),
          persona: _personaController.text.trim(),
          clearColor: _color == null,
          color: _color,
          providerId: providerId,
          clearModel: effectiveModel == null,
          model: effectiveModel,
          clearThinkingLevel: _thinkingLevel == null,
          thinkingLevel: _thinkingLevel,
          clearSubSessionProvider: _subSessionProviderId == null,
          subSessionProviderId: _subSessionProviderId,
          clearSubSessionModel: effectiveSubModel == null,
          subSessionModel: effectiveSubModel,
          clearSubSessionThinkingLevel: effectiveSubThinking == null,
          subSessionThinkingLevel: effectiveSubThinking,
          clearVoiceModel: _voiceModel == null,
          voiceModel: _voiceModel,
          clearVoiceName: effectiveVoiceName == null,
          voiceName: effectiveVoiceName,
          heartbeatMinutes: heartbeatMinutes,
          sessionIdleMinutes: idleMinutes,
          maxContextTokens: maxTokens,
          maxSessionTurns: maxTurns,
          clearQuietHours: !_quietHoursEnabled,
          quietHoursStart: quietStart,
          quietHoursEnd: quietEnd,
          autoApproveWatchers: _autoApproveWatchers,
          paused: _paused,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop<Buddy>(result);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not save Buddy: $error', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _delete() async {
    final Buddy? existing = widget.existing;
    if (existing == null || _deleting) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text('Delete ${existing.name}?'),
        content: Text(
          'This stops any running process and permanently deletes '
          '${existing.name}\'s SQLite database, chat history, memos, and watchers.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      final AppData data = AppScope.of(context);
      await data.buddies.deleteBuddy(widget.daemonId, existing.id);
      if (data.selection.selectedBuddyId == existing.id) {
        data.selection.selectDaemon(widget.daemonId);
      }
      if (!mounted) return;
      Navigator.of(context).pop<Buddy?>(null);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not delete Buddy: $error', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isEdit = widget.existing != null;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<String> models = _selectableModels;
    final List<String> subModels = _selectableSubModels;

    return Scaffold(
      appBar: AppBar(
        title: Text(isEdit ? 'Configure ${widget.existing!.name}' : 'New Buddy'),
        actions: <Widget>[
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              key: const Key('buddy-config-save'),
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : (isEdit ? 'Save' : 'Create')),
            ),
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            if (_loadError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  'Could not load providers: $_loadError',
                  style: TextStyle(color: scheme.error),
                ),
              ),
            TextFormField(
              key: const Key('buddy-config-name'),
              controller: _nameController,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. Ops Buddy, Research Companion',
                border: OutlineInputBorder(),
              ),
              validator: (String? value) {
                final String trimmed = (value ?? '').trim();
                if (trimmed.isEmpty) return 'Name is required';
                if (trimmed.length > kMaxBuddyNameLength) {
                  return 'At most $kMaxBuddyNameLength characters';
                }
                return null;
              },
            ),
            const SizedBox(height: 16),
            BuddyColorPicker(
              value: _color,
              onChanged: (String? next) => setState(() => _color = next),
            ),
            const SizedBox(height: 16),
            TextFormField(
              key: const Key('buddy-config-persona'),
              controller: _personaController,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: 'Persona & Instructions (optional)',
                hintText:
                    'What should this Buddy care about, watch, and how should it communicate?',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            Text('Harness & Model', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            if (_loadingProviders)
              const LinearProgressIndicator()
            else
              DropdownButtonFormField<String>(
                key: const Key('buddy-config-provider'),
                initialValue: _providers.any((ProviderInfo p) => p.id == _providerId)
                    ? _providerId
                    : null,
                decoration: const InputDecoration(
                  labelText: 'Harness',
                  border: OutlineInputBorder(),
                ),
                items: <DropdownMenuItem<String>>[
                  for (final ProviderInfo p in _providers)
                    DropdownMenuItem<String>(
                      value: p.id,
                      child: Text(
                        p.available ? p.name : '${p.name} (unavailable)',
                      ),
                    ),
                ],
                onChanged: (String? value) {
                  if (value == null) return;
                  final ProviderInfo? match = _providers
                      .where((ProviderInfo p) => p.id == value)
                      .firstOrNull;
                  setState(() {
                    _providerId = value;
                    _model = null;
                    _customModelController.clear();
                    _advertisedModels = match?.models ?? const <String>[];
                    _thinkingLevel = null;
                    _advertisedThinkingLevels = const <String>[];
                  });
                },
              ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: models.isNotEmpty
                      ? _ModelPickerField(
                          key: const Key('buddy-config-model'),
                          labelText: 'Model',
                          value: _model,
                          defaultLabel: 'Harness default',
                          providerQualified: _isProviderQualified(_providerId),
                          onTap: () => showModelPicker(
                            context,
                            models: models,
                            model: _model,
                            providerQualified: _isProviderQualified(
                              _providerId,
                            ),
                            defaultLabel: 'Harness default',
                            onSelectDefault: () => setState(() {
                              _model = null;
                              _customModelController.clear();
                            }),
                            onChanged: (String value) => setState(() {
                              _model = value;
                              _customModelController.text = value;
                            }),
                          ),
                        )
                      : TextFormField(
                          key: const Key('buddy-config-model-text'),
                          controller: _customModelController,
                          decoration: const InputDecoration(
                            labelText: 'Model (optional)',
                            hintText: 'Leave blank for harness default',
                            border: OutlineInputBorder(),
                          ),
                        ),
                ),
                if (isEdit) ...<Widget>[
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: _probing ? null : _probeModels,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: Text(_probing ? 'Probing…' : 'Probe'),
                  ),
                ],
              ],
            ),
            if (_advertisedThinkingLevels.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              DropdownButtonFormField<String?>(
                initialValue: _advertisedThinkingLevels.contains(_thinkingLevel)
                    ? _thinkingLevel
                    : null,
                decoration: const InputDecoration(
                  labelText: 'Thinking level',
                  border: OutlineInputBorder(),
                ),
                items: <DropdownMenuItem<String?>>[
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('Harness default'),
                  ),
                  for (final String level in _advertisedThinkingLevels)
                    DropdownMenuItem<String?>(
                      value: level,
                      child: Text(level),
                    ),
                ],
                onChanged: (String? value) =>
                    setState(() => _thinkingLevel = value),
              ),
            ],
            const SizedBox(height: 20),
            Text(
              'Delegated Sessions',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              'Regular SpeedDial sessions started by this Buddy inherit its '
              'harness and model by default.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            if (!_loadingProviders)
              DropdownButtonFormField<String?>(
                key: const Key('buddy-config-sub-provider'),
                initialValue:
                    _subSessionProviderId != null &&
                        _providers.any(
                          (ProviderInfo p) => p.id == _subSessionProviderId,
                        )
                    ? _subSessionProviderId
                    : null,
                decoration: const InputDecoration(
                  labelText: 'Session harness',
                  border: OutlineInputBorder(),
                ),
                items: <DropdownMenuItem<String?>>[
                  DropdownMenuItem<String?>(
                    value: null,
                    child: Text(
                      'Same as Buddy${_providerId == null ? '' : ' ($_providerId)'}',
                    ),
                  ),
                  for (final ProviderInfo p in _providers)
                    DropdownMenuItem<String?>(
                      value: p.id,
                      child: Text(
                        p.available ? p.name : '${p.name} (unavailable)',
                      ),
                    ),
                ],
                onChanged: (String? value) {
                  setState(() {
                    _subSessionProviderId = value;
                    _subSessionModel = null;
                    _subModelController.clear();
                    _subThinkingController.clear();
                  });
                },
              ),
            const SizedBox(height: 12),
            if (subModels.isNotEmpty)
              _ModelPickerField(
                key: const Key('buddy-config-sub-model'),
                labelText: 'Session model',
                value: _subSessionModel,
                defaultLabel: _subSessionProviderId == null
                    ? 'Same as Buddy'
                    : 'Harness default',
                providerQualified: _isProviderQualified(
                  _subSessionProviderId ?? _providerId,
                ),
                onTap: () => showModelPicker(
                  context,
                  models: subModels,
                  model: _subSessionModel,
                  providerQualified: _isProviderQualified(
                    _subSessionProviderId ?? _providerId,
                  ),
                  defaultLabel: _subSessionProviderId == null
                      ? 'Same as Buddy'
                      : 'Harness default',
                  onSelectDefault: () => setState(() {
                    _subSessionModel = null;
                    _subModelController.clear();
                  }),
                  onChanged: (String value) => setState(() {
                    _subSessionModel = value;
                    _subModelController.text = value;
                  }),
                ),
              )
            else
              TextFormField(
                key: const Key('buddy-config-sub-model-text'),
                controller: _subModelController,
                decoration: InputDecoration(
                  labelText: 'Session model (optional)',
                  hintText: _subSessionProviderId == null
                      ? 'Leave blank to use Buddy\'s model'
                      : 'Leave blank for harness default',
                  border: const OutlineInputBorder(),
                ),
              ),
            const SizedBox(height: 12),
            TextFormField(
              key: const Key('buddy-config-sub-thinking'),
              controller: _subThinkingController,
              decoration: InputDecoration(
                labelText: 'Session thinking level (optional)',
                hintText: _subSessionProviderId == null
                    ? 'Leave blank to use Buddy\'s thinking level'
                    : 'Leave blank for harness default',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Proactivity & Session Rotation',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Periodic heartbeat'),
              subtitle: const Text(
                'Wake Buddy on a schedule to check memos and context (60 min minimum).',
              ),
              value: _heartbeatEnabled,
              onChanged: (bool v) => setState(() => _heartbeatEnabled = v),
            ),
            if (_heartbeatEnabled) ...<Widget>[
              TextFormField(
                key: const Key('buddy-config-heartbeat'),
                controller: _heartbeatController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Heartbeat interval (minutes, >= 60)',
                  border: OutlineInputBorder(),
                ),
                validator: (String? value) {
                  final int? n = int.tryParse((value ?? '').trim());
                  if (n == null || n < kMinBuddyHeartbeatMinutes) {
                    return 'Must be at least $kMinBuddyHeartbeatMinutes minutes';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: <Widget>[
                Expanded(
                  child: TextFormField(
                    controller: _idleController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Session idle rotation (min)',
                      border: OutlineInputBorder(),
                    ),
                    validator: (String? value) {
                      final int? n = int.tryParse((value ?? '').trim());
                      if (n == null || n < 1) return 'Must be >= 1';
                      return null;
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextFormField(
                    controller: _maxTurnsController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Max turns / session (0 = off)',
                      border: OutlineInputBorder(),
                    ),
                    validator: (String? value) {
                      final int? n = int.tryParse((value ?? '').trim());
                      if (n == null || n < 0) return 'Must be >= 0';
                      return null;
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _maxTokensController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Max context tokens before rotating (0 = off)',
                border: OutlineInputBorder(),
              ),
              validator: (String? value) {
                final int? n = int.tryParse((value ?? '').trim());
                if (n == null || n < 0) return 'Must be >= 0';
                return null;
              },
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Quiet hours'),
              subtitle: const Text(
                'Suppress periodic heartbeats during local quiet hours.',
              ),
              value: _quietHoursEnabled,
              onChanged: (bool v) => setState(() => _quietHoursEnabled = v),
            ),
            if (_quietHoursEnabled)
              Row(
                children: <Widget>[
                  Expanded(
                    child: TextFormField(
                      controller: _quietStartController,
                      decoration: const InputDecoration(
                        labelText: 'Start (HH:MM)',
                        border: OutlineInputBorder(),
                      ),
                      validator: (String? v) =>
                          isValidBuddyQuietTime((v ?? '').trim())
                          ? null
                          : 'Use 24h HH:MM',
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      controller: _quietEndController,
                      decoration: const InputDecoration(
                        labelText: 'End (HH:MM)',
                        border: OutlineInputBorder(),
                      ),
                      validator: (String? v) =>
                          isValidBuddyQuietTime((v ?? '').trim())
                          ? null
                          : 'Use 24h HH:MM',
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 16),
            SwitchListTile(
              key: const Key('buddy-config-auto-approve-watchers'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Auto-approve watcher scripts'),
              subtitle: const Text(
                'When off (default), watcher scripts created or edited by Buddy '
                'require 1-click approval before running.',
              ),
              value: _autoApproveWatchers,
              onChanged: (bool v) => setState(() => _autoApproveWatchers = v),
            ),
            const SizedBox(height: 20),
            Text('Voice Calls', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              'Hands-free Android voice calls via Gemini Live Interactions. '
              'Requires GEMINI_API_KEY in Daemon Environment.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<String?>(
              key: const Key('buddy-config-voice-model'),
              initialValue:
                  _voiceModel != null &&
                      kBuddyVoiceModels.contains(_voiceModel)
                  ? _voiceModel
                  : null,
              decoration: const InputDecoration(
                labelText: 'Voice model',
                border: OutlineInputBorder(),
              ),
              items: const <DropdownMenuItem<String?>>[
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text('Default ($kDefaultBuddyVoiceModel)'),
                ),
                DropdownMenuItem<String?>(
                  value: 'gemini-live-duplex-1',
                  child: Text('gemini-live-duplex-1 (Full-duplex)'),
                ),
                DropdownMenuItem<String?>(
                  value: 'gemini-live-1',
                  child: Text('gemini-live-1 (Turn-based, 70+ languages)'),
                ),
              ],
              onChanged: (String? value) => setState(() => _voiceModel = value),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: const Key('buddy-config-voice-name'),
              controller: _voiceNameController,
              decoration: const InputDecoration(
                labelText: 'Voice preset (optional)',
                hintText: 'Default: $kDefaultBuddyVoiceName',
                border: OutlineInputBorder(),
              ),
              validator: (String? value) {
                final String trimmed = (value ?? '').trim();
                if (trimmed.length > kMaxBuddyVoiceNameLength) {
                  return 'At most $kMaxBuddyVoiceNameLength characters';
                }
                return null;
              },
            ),
            if (isEdit) ...<Widget>[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Paused'),
                subtitle: const Text(
                  'Pause all heartbeats and watcher polling without deleting state.',
                ),
                value: _paused,
                onChanged: (bool v) => setState(() => _paused = v),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            'SQLite state file',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                          const SizedBox(height: 2),
                          SelectableText(
                            widget.existing!.dbPath,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(fontFamily: 'monospace'),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Copy DB path',
                      icon: const Icon(Icons.copy, size: 16),
                      onPressed: () {
                        Clipboard.setData(
                          ClipboardData(text: widget.existing!.dbPath),
                        );
                        showToast(
                          context,
                          'Copied database path',
                          tone: ToastTone.success,
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const Key('buddy-config-delete'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: scheme.error,
                    side: BorderSide(color: scheme.error),
                  ),
                  onPressed: _deleting ? null : _delete,
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: Text(_deleting ? 'Deleting…' : 'Delete Buddy'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Outlined form field that opens the searchable, provider-filterable
/// [showModelPicker] dialog instead of a flat dropdown menu.
class _ModelPickerField extends StatelessWidget {
  const _ModelPickerField({
    super.key,
    required this.labelText,
    required this.value,
    required this.defaultLabel,
    required this.providerQualified,
    required this.onTap,
  });

  final String labelText;
  final String? value;
  final String defaultLabel;
  final bool providerQualified;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String? selected = (value == null || value!.isEmpty) ? null : value;
    final int slash =
        selected != null && providerQualified ? selected.indexOf('/') : -1;
    final Widget label = selected == null
        ? Text(
            defaultLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        : slash > 0 && slash < selected.length - 1
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                selected.substring(slash + 1),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyLarge,
              ),
              Text(
                selected.substring(0, slash),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          )
        : Text(
            selected,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyLarge,
          );

    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: labelText,
          border: const OutlineInputBorder(),
          suffixIcon: const Icon(Icons.arrow_drop_down),
        ),
        child: label,
      ),
    );
  }
}
