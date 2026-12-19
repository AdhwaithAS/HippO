import 'dart:typed_data';

enum ApprovalMode { readOnly, askBeforeWrite, autoSafe }

extension ApprovalModeWire on ApprovalMode {
  String get wireValue => switch (this) {
    ApprovalMode.readOnly => 'read_only',
    ApprovalMode.askBeforeWrite => 'ask_before_write',
    ApprovalMode.autoSafe => 'auto_safe',
  };

  String get label => switch (this) {
    ApprovalMode.readOnly => 'Read-Only',
    ApprovalMode.askBeforeWrite => 'Ask Before Write',
    ApprovalMode.autoSafe => 'YOLO',
  };

  static ApprovalMode fromWire(String? raw) => switch (raw) {
    'read_only' => ApprovalMode.readOnly,
    'ask_before_write' => ApprovalMode.askBeforeWrite,
    _ => ApprovalMode.autoSafe,
  };
}

class WorkspaceInfo {
  final String id;
  final String name;
  final String rootPath;
  final bool ideConnected;

  WorkspaceInfo({
    required this.id,
    required this.name,
    required this.rootPath,
    required this.ideConnected,
  });

  factory WorkspaceInfo.fromJson(Map<String, dynamic> map) => WorkspaceInfo(
    id: map['id'] as String,
    name: map['name'] as String,
    rootPath: map['root_path'] as String,
    ideConnected: map['ide_connected'] as bool? ?? false,
  );
}

class ModelOption {
  final String id;
  final String label;

  ModelOption({required this.id, required this.label});

  factory ModelOption.fromJson(dynamic raw) {
    if (raw is String) {
      return ModelOption(id: raw, label: raw);
    }
    final map = raw as Map<String, dynamic>;
    final id = map['id'] as String;
    return ModelOption(id: id, label: map['label'] as String? ?? id);
  }
}

class AdapterInfo {
  final String id;
  final String displayName;
  final bool available;
  final List<ModelOption> models;

  AdapterInfo({
    required this.id,
    required this.displayName,
    required this.available,
    this.models = const [],
  });

  factory AdapterInfo.fromJson(Map<String, dynamic> map) => AdapterInfo(
    id: map['id'] as String,
    displayName: map['display_name'] as String,
    available: map['available'] as bool? ?? false,
    models:
        (map['models'] as List?)
            ?.map((e) => ModelOption.fromJson(e))
            .toList() ??
        const [],
  );
}

class TreeEntry {
  final String name;
  final String path;
  final bool isDir;
  final int sizeBytes;

  TreeEntry({
    required this.name,
    required this.path,
    required this.isDir,
    required this.sizeBytes,
  });

  factory TreeEntry.fromJson(Map<String, dynamic> map) => TreeEntry(
    name: map['name'] as String,
    path: map['path'] as String,
    isDir: map['is_dir'] as bool? ?? false,
    sizeBytes: map['size_bytes'] as int? ?? 0,
  );
}

class QuotaStatus {
  final String provider;
  final String displayName;
  final double? remainingPercent;
  final int usedRequestsWindow;
  final int estimatedTokensWindow;
  final DateTime? resetAt;
  final String confidence;
  final String sourceNote;

  QuotaStatus({
    required this.provider,
    required this.displayName,
    required this.remainingPercent,
    required this.usedRequestsWindow,
    required this.estimatedTokensWindow,
    required this.resetAt,
    required this.confidence,
    required this.sourceNote,
  });

  factory QuotaStatus.fromJson(Map<String, dynamic> map) => QuotaStatus(
    provider: map['provider'] as String,
    displayName: map['display_name'] as String,
    remainingPercent: (map['remaining_percent'] as num?)?.toDouble(),
    usedRequestsWindow: map['used_requests_window'] as int? ?? 0,
    estimatedTokensWindow: map['estimated_tokens_window'] as int? ?? 0,
    resetAt: map['reset_at'] != null
        ? DateTime.parse(map['reset_at'] as String).toLocal()
        : null,
    confidence: map['confidence'] as String? ?? 'estimated',
    sourceNote: map['source_note'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {
    'provider': provider,
    'display_name': displayName,
    'remaining_percent': remainingPercent,
    'used_requests_window': usedRequestsWindow,
    'estimated_tokens_window': estimatedTokensWindow,
    'reset_at': resetAt?.toUtc().toIso8601String(),
    'confidence': confidence,
    'source_note': sourceNote,
  };

  QuotaStatus copyWith({
    double? remainingPercent,
    int? usedRequestsWindow,
    int? estimatedTokensWindow,
    DateTime? resetAt,
    bool clearResetAt = false,
  }) => QuotaStatus(
    provider: provider,
    displayName: displayName,
    remainingPercent: remainingPercent ?? this.remainingPercent,
    usedRequestsWindow: usedRequestsWindow ?? this.usedRequestsWindow,
    estimatedTokensWindow: estimatedTokensWindow ?? this.estimatedTokensWindow,
    resetAt: clearResetAt ? null : (resetAt ?? this.resetAt),
    confidence: confidence,
    sourceNote: sourceNote,
  );
}

class PendingApproval {
  final String approvalId;
  final String jobId;
  final String title;
  final String commandOrDiff;

  PendingApproval({
    required this.approvalId,
    required this.jobId,
    required this.title,
    required this.commandOrDiff,
  });
}

class PendingQuotaResumeInfo {
  final String id;
  final String workspaceId;
  final String conversationId;
  final String adapter;
  final String? model;
  final String promptPreview;
  final DateTime? resumeAt;

  PendingQuotaResumeInfo({
    required this.id,
    required this.workspaceId,
    required this.conversationId,
    required this.adapter,
    this.model,
    required this.promptPreview,
    this.resumeAt,
  });

  factory PendingQuotaResumeInfo.fromJson(Map<String, dynamic> map) =>
      PendingQuotaResumeInfo(
        id: map['id'] as String,
        workspaceId: map['workspace_id'] as String,
        conversationId: map['conversation_id'] as String,
        adapter: map['adapter'] as String,
        model: map['model'] as String?,
        promptPreview: map['prompt_preview'] as String? ?? 'Continue',
        resumeAt: map['resume_at'] != null
            ? DateTime.parse(map['resume_at'] as String).toLocal()
            : null,
      );
}

enum FileViewKind { code, image, video }

const Set<String> _imageExtensions = {
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'ico',
  'wbmp',
};

const Set<String> _videoExtensions = {
  'mp4',
  'm4v',
  'mov',
  'webm',
  'mkv',
  'avi',
  '3gp',
  'ts',
  'flv',
  'ogv',
};

String _lowerFileExtension(String path) {
  final norm = path.replaceAll('\\', '/');
  final name = norm.split('/').last.toLowerCase();
  final dot = name.lastIndexOf('.');
  return dot != -1 ? name.substring(dot + 1) : '';
}

FileViewKind detectFileViewKind(String path) {
  final ext = _lowerFileExtension(path);
  if (_imageExtensions.contains(ext)) return FileViewKind.image;
  if (_videoExtensions.contains(ext)) return FileViewKind.video;
  return FileViewKind.code;
}

String guessMimeTypeForPath(String path) {
  return switch (_lowerFileExtension(path)) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'bmp' => 'image/bmp',
    'ico' => 'image/x-icon',
    'svg' => 'image/svg+xml',
    'mp4' || 'm4v' => 'video/mp4',
    'webm' => 'video/webm',
    'mov' => 'video/quicktime',
    'mkv' => 'video/x-matroska',
    'avi' => 'video/x-msvideo',
    '3gp' => 'video/3gpp',
    'ogv' => 'video/ogg',
    'pdf' => 'application/pdf',
    'zip' => 'application/zip',
    'json' => 'application/json',
    'html' || 'htm' => 'text/html',
    'css' => 'text/css',
    'js' || 'mjs' => 'application/javascript',
    _ => 'application/octet-stream',
  };
}

class FileSnapshot {
  final String workspaceId;
  final String path;
  final String content;
  final String sha256;
  final bool dirtyInIde;
  final bool truncated;
  final FileViewKind viewKind;
  final Uint8List? binaryBytes;
  final String? mimeType;
  final int? totalBytes;

  FileSnapshot({
    required this.workspaceId,
    required this.path,
    required this.content,
    required this.sha256,
    required this.dirtyInIde,
    required this.truncated,
    this.viewKind = FileViewKind.code,
    this.binaryBytes,
    this.mimeType,
    this.totalBytes,
  });
}

class FileBytesChunk {
  final String workspaceId;
  final String path;
  final int offset;
  final int totalBytes;
  final String dataB64;
  final String mimeType;
  final String sha256;
  final bool eof;

  FileBytesChunk({
    required this.workspaceId,
    required this.path,
    required this.offset,
    required this.totalBytes,
    required this.dataB64,
    required this.mimeType,
    required this.sha256,
    required this.eof,
  });

  factory FileBytesChunk.fromJson(Map<String, dynamic> j) => FileBytesChunk(
    workspaceId: j['workspace_id'] as String,
    path: j['path'] as String,
    offset: (j['offset'] as num?)?.toInt() ?? 0,
    totalBytes: (j['total_bytes'] as num?)?.toInt() ?? 0,
    dataB64: (j['data_b64'] as String?) ?? '',
    mimeType: (j['mime_type'] as String?) ?? 'application/octet-stream',
    sha256: (j['sha256'] as String?) ?? '',
    eof: j['eof'] as bool? ?? true,
  );
}

class ConversationSummary {
  final String id;
  final String workspaceId;
  final String adapter;
  final String title;
  final int updatedAt;
  final int messageCount;
  final String? activeStatus;

  ConversationSummary({
    required this.id,
    required this.workspaceId,
    required this.adapter,
    required this.title,
    required this.updatedAt,
    required this.messageCount,
    this.activeStatus,
  });

  bool get isRunning =>
      activeStatus == 'running' || activeStatus == 'waiting_approval';

  ConversationSummary copyWith({
    String? title,
    String? activeStatus,
    bool clearActiveStatus = false,
  }) => ConversationSummary(
    id: id,
    workspaceId: workspaceId,
    adapter: adapter,
    title: title ?? this.title,
    updatedAt: updatedAt,
    messageCount: messageCount,
    activeStatus: clearActiveStatus
        ? null
        : (activeStatus ?? this.activeStatus),
  );

  factory ConversationSummary.fromJson(Map<String, dynamic> j) =>
      ConversationSummary(
        id: j['id'] as String,
        workspaceId: j['workspace_id'] as String,
        adapter: j['adapter'] as String,
        title: j['title'] as String? ?? 'New chat',
        updatedAt: _timestampMillis(j['updated_at']),
        messageCount: (j['message_count'] as num?)?.toInt() ?? 0,
        activeStatus: j['active_status'] as String?,
      );
}

/// The daemon serializes timestamps as RFC-3339 strings (`DateTime<Utc>`),
/// while older builds used epoch milliseconds. Accept both so a protocol
/// timestamp never aborts message dispatch.
int _timestampMillis(dynamic raw) {
  if (raw is num) return raw.toInt();
  if (raw is String && raw.isNotEmpty) {
    return DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0;
  }
  return 0;
}

DateTime? _dateTimeOrNull(dynamic raw) {
  if (raw is String && raw.isNotEmpty) {
    return DateTime.tryParse(raw)?.toLocal();
  }
  if (raw is num) {
    return DateTime.fromMillisecondsSinceEpoch(
      raw.toInt(),
      isUtc: true,
    ).toLocal();
  }
  return null;
}

class ConversationTurn {
  final String jobId;
  final String adapter;
  final String prompt;
  final String output;
  final List<String> tools;
  final String status;
  final DateTime? startedAt;
  final DateTime? completedAt;

  ConversationTurn({
    required this.jobId,
    required this.adapter,
    required this.prompt,
    required this.output,
    required this.tools,
    required this.status,
    this.startedAt,
    this.completedAt,
  });

  factory ConversationTurn.fromJson(Map<String, dynamic> j) => ConversationTurn(
    jobId: j['job_id'] as String,
    adapter: j['adapter'] as String,
    prompt: j['prompt'] as String,
    output: j['output'] as String? ?? '',
    tools: (j['tools'] as List? ?? []).cast<String>(),
    status: j['status'] as String? ?? 'completed',
    startedAt: _dateTimeOrNull(j['started_at']),
    completedAt: _dateTimeOrNull(j['completed_at']),
  );
}

class GitChangedFile {
  final String path;
  final String? oldPath;
  final String status;
  final int additions;
  final int deletions;
  final bool isBinary;

  const GitChangedFile({
    required this.path,
    this.oldPath,
    required this.status,
    required this.additions,
    required this.deletions,
    this.isBinary = false,
  });

  factory GitChangedFile.fromJson(Map<String, dynamic> j) => GitChangedFile(
    path: j['path'] as String,
    oldPath: j['old_path'] as String?,
    status: (j['status'] as String? ?? 'M').toUpperCase(),
    additions: (j['additions'] as num?)?.toInt() ?? 0,
    deletions: (j['deletions'] as num?)?.toInt() ?? 0,
    isBinary: j['is_binary'] as bool? ?? false,
  );
}

class GitCommitSummary {
  final String hash;
  final String shortHash;
  final String subject;
  final String author;
  final DateTime? authoredAt;
  final List<GitChangedFile> files;
  final int totalAdditions;
  final int totalDeletions;

  const GitCommitSummary({
    required this.hash,
    required this.shortHash,
    required this.subject,
    required this.author,
    required this.authoredAt,
    required this.files,
    required this.totalAdditions,
    required this.totalDeletions,
  });

  factory GitCommitSummary.fromJson(Map<String, dynamic> j) {
    final files =
        (j['files'] as List?)
            ?.map((e) => GitChangedFile.fromJson(e as Map<String, dynamic>))
            .toList() ??
        const <GitChangedFile>[];
    return GitCommitSummary(
      hash: j['hash'] as String,
      shortHash: j['short_hash'] as String? ?? '',
      subject: j['subject'] as String? ?? '',
      author: j['author'] as String? ?? '',
      authoredAt: _dateTimeOrNull(j['authored_at']),
      files: files,
      totalAdditions: (j['total_additions'] as num?)?.toInt() ?? 0,
      totalDeletions: (j['total_deletions'] as num?)?.toInt() ?? 0,
    );
  }
}

class GitHistorySnapshot {
  final String workspaceId;
  final bool isGitRepo;
  final String? branch;
  final List<GitChangedFile> workingFiles;
  final String workingDiff;
  final List<GitCommitSummary> commits;
  final bool hasMoreCommits;

  const GitHistorySnapshot({
    required this.workspaceId,
    required this.isGitRepo,
    required this.branch,
    required this.workingFiles,
    required this.workingDiff,
    required this.commits,
    required this.hasMoreCommits,
  });

  factory GitHistorySnapshot.fromJson(Map<String, dynamic> j) =>
      GitHistorySnapshot(
        workspaceId: j['workspace_id'] as String,
        isGitRepo: j['is_git_repo'] as bool? ?? true,
        branch: j['branch'] as String?,
        workingFiles:
            (j['working_files'] as List?)
                ?.map((e) => GitChangedFile.fromJson(e as Map<String, dynamic>))
                .toList() ??
            const <GitChangedFile>[],
        workingDiff: j['working_diff'] as String? ?? '',
        commits:
            (j['commits'] as List?)
                ?.map(
                  (e) => GitCommitSummary.fromJson(e as Map<String, dynamic>),
                )
                .toList() ??
            const <GitCommitSummary>[],
        hasMoreCommits: j['has_more_commits'] as bool? ?? false,
      );
}

class DiffFileDetail {
  final String workspaceId;
  final String? commitHash;
  final String path;
  final String diff;
  final String? fileContent;
  final bool truncated;

  const DiffFileDetail({
    required this.workspaceId,
    required this.commitHash,
    required this.path,
    required this.diff,
    required this.fileContent,
    required this.truncated,
  });
}

class PreviewPortInfo {
  final int port;
  final String? processName;
  final String label;

  const PreviewPortInfo({
    required this.port,
    this.processName,
    required this.label,
  });

  factory PreviewPortInfo.fromJson(Map<String, dynamic> j) => PreviewPortInfo(
    port: (j['port'] as num).toInt(),
    processName: j['process_name'] as String?,
    label: j['label'] as String? ?? 'localhost:${j['port']}',
  );
}

class HttpHeaderEntry {
  final String name;
  final String value;

  const HttpHeaderEntry({required this.name, required this.value});

  factory HttpHeaderEntry.fromJson(Map<String, dynamic> j) => HttpHeaderEntry(
    name: j['name'] as String? ?? '',
    value: j['value'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {'name': name, 'value': value};
}

class ProxyHttpResponse {
  final String requestId;
  final int status;
  final List<HttpHeaderEntry> headers;
  final String bodyB64;
  final bool truncated;
  final String? error;

  const ProxyHttpResponse({
    required this.requestId,
    required this.status,
    required this.headers,
    required this.bodyB64,
    required this.truncated,
    this.error,
  });

  factory ProxyHttpResponse.fromJson(Map<String, dynamic> j) =>
      ProxyHttpResponse(
        requestId: j['request_id'] as String? ?? '',
        status: (j['status'] as num?)?.toInt() ?? 502,
        headers:
            (j['headers'] as List?)
                ?.map(
                  (e) => HttpHeaderEntry.fromJson(e as Map<String, dynamic>),
                )
                .toList() ??
            const <HttpHeaderEntry>[],
        bodyB64: j['body_b64'] as String? ?? '',
        truncated: j['truncated'] as bool? ?? false,
        error: j['error'] as String?,
      );
}
