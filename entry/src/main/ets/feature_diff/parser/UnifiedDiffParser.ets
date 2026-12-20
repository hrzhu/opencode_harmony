import { FileDiffDto, FileDiffStatus } from 'core_model';
import { MarkdownBlockItem, ToolCardFileSummary } from '../../feature_chat/markdown/MarkdownModel';

/**
 * 扁平一维 Diff 列表行类型（严禁双层嵌套列表破坏 LazyForEach 虚拟化）
 */
export type DiffRowKind =
  | 'FILE_HEADER'
  | 'HUNK_HEADER'
  | 'ADD'
  | 'DEL'
  | 'CONTEXT'
  | 'META'
  | 'TRUNCATE_EXPAND';

/**
 * 单个解析后的行级变更条目
 */
export interface ParsedDiffLine {
  kind: 'HUNK_HEADER' | 'ADD' | 'DEL' | 'CONTEXT' | 'META';
  oldLineNumber?: number;
  newLineNumber?: number;
  prefix: string;
  content: string;
  rawLine: string;
}

/**
 * 单个解析后的文件变更模型
 */
export interface ParsedDiffFile {
  fileKey: string;
  path: string;
  displayName: string;
  directoryPath: string;
  status: FileDiffStatus;
  additions: number;
  deletions: number;
  lines: ParsedDiffLine[];
  rawPatch: string;
  defaultCollapsed: boolean;
  isLargeTruncatable: boolean;
}

/**
 * 解析汇总结果（包含全部文件与会话级增删统计）
 */
export interface ParsedDiffDocument {
  files: ParsedDiffFile[];
  totalFiles: number;
  totalAdditions: number;
  totalDeletions: number;
}

/**
 * 拍平后的单行虚拟化视图模型（供 DiffListDataSource / LazyForEach 消费）
 */
export interface DiffRowItem {
  rowKey: string;
  fileKey: string;
  filePath: string;
  kind: DiffRowKind;
  oldLineNumber?: number;
  newLineNumber?: number;
  prefix: string;
  content: string;
  // FILE_HEADER 专属元数据
  fileStatus?: FileDiffStatus;
  fileAdditions?: number;
  fileDeletions?: number;
  fileLineCount?: number;
  collapsed?: boolean;
  rawPatch?: string;
  // TRUNCATE_EXPAND 专属元数据
  hiddenLineCount?: number;
}

interface HunkHeaderRange {
  oldStart: number;
  newStart: number;
}

interface SyntheticDiffResult {
  lines: ParsedDiffLine[];
  additions: number;
  deletions: number;
  rawPatch: string;
}

interface DisplayPathParts {
  fileName: string;
  directory: string;
}

interface ToolWriteInputSnippet {
  path?: string;
  filePath?: string;
  file_path?: string;
  file?: string;
  content?: string;
  oldString?: string;
  newString?: string;
  old_string?: string;
  new_string?: string;
}

export const AUTO_COLLAPSE_FILE_COUNT_THRESHOLD: number = 8;
export const AUTO_COLLAPSE_LINE_COUNT_THRESHOLD: number = 200;
export const LARGE_FILE_TRUNCATE_THRESHOLD: number = 3000;
export const LARGE_FILE_PREVIEW_LINES: number = 300;

/**
 * 严格类型 Unified Diff 解析器、多源融合器与一维扁平化构建器（PRD 第 5.6 节）
 *
 * - 支持标准 Unified Diff（`@@ -a,b +c,d @@`）及多文件合并补丁解析
 * - 支持 `before` / `after` 全文降级生成可读行级变更
 * - 支持将服务端 `GET /api/session/:id/diff` 与会话已水合 `ToolCard`（edit/write/patch）变更融合
 * - 空补丁、二进制文件与异常格式安全兜底，绝不抛出未捕获异常阻断页面渲染
 */
export class UnifiedDiffParser {
  /**
   * 从已水合的会话转录块（ToolCard）提取代码变更列表
   */
  public static extractDiffsFromTranscriptBlocks(blocks: MarkdownBlockItem[]): FileDiffDto[] {
    const byNormalizedPath: Map<string, FileDiffDto> = new Map<string, FileDiffDto>();
    const orderedKeys: string[] = [];

    for (let i: number = 0; i < blocks.length; i++) {
      const block: MarkdownBlockItem = blocks[i];
      if (block.blockType !== 'TOOL_CARD') {
        continue;
      }

      const lowerTool: string = block.toolName.trim().toLowerCase();
      const files: ToolCardFileSummary[] = block.toolFiles;

      if (files.length > 0) {
        for (let j: number = 0; j < files.length; j++) {
          const summary: ToolCardFileSummary = files[j];
          const cleanPath: string = summary.path.trim();
          if (cleanPath.length === 0) {
            continue;
          }
          const inferredStatus: FileDiffStatus = UnifiedDiffParser.inferStatusFromToolAndPatch(
            lowerTool,
            summary.patch,
            summary.additions,
            summary.deletions
          );
          const candidate: FileDiffDto = {
            file: cleanPath,
            path: cleanPath,
            status: inferredStatus,
            additions: summary.additions,
            deletions: summary.deletions,
            patch: summary.patch
          };
          UnifiedDiffParser.mergeCandidateIntoMap(byNormalizedPath, orderedKeys, candidate);
        }
        continue;
      }

      // 若 edit / write 工具卡未携带 metadata.files，尝试从输入 JSON 降级提取
      if (lowerTool === 'write' || lowerTool === 'edit' || lowerTool === 'patch') {
        const fallbackCandidate: FileDiffDto | undefined =
          UnifiedDiffParser.tryExtractDiffFromToolInput(lowerTool, block.toolInputJson, block.toolSummary);
        if (fallbackCandidate !== undefined) {
          UnifiedDiffParser.mergeCandidateIntoMap(byNormalizedPath, orderedKeys, fallbackCandidate);
        }
      }
    }

    const result: FileDiffDto[] = [];
    for (let i: number = 0; i < orderedKeys.length; i++) {
      const item: FileDiffDto | undefined = byNormalizedPath.get(orderedKeys[i]);
      if (item !== undefined) {
        result.push(item);
      }
    }
    return result;
  }

  /**
   * 融合服务端 Diff（优先）与会话 ToolCard 聚合 Diff（优雅降级与补全缺失补丁）
   */
  public static mergeDiffSources(
    serverDiffs: FileDiffDto[] | undefined,
    toolCardDiffs: FileDiffDto[]
  ): FileDiffDto[] {
    const merged: Map<string, FileDiffDto> = new Map<string, FileDiffDto>();
    const orderedKeys: string[] = [];

    if (serverDiffs !== undefined && serverDiffs.length > 0) {
      for (let i: number = 0; i < serverDiffs.length; i++) {
        const item: FileDiffDto = serverDiffs[i];
        const rawPath: string = UnifiedDiffParser.resolveDtoPath(item);
        if (rawPath.length === 0) {
          continue;
        }
        const key: string = UnifiedDiffParser.normalizePathKey(rawPath);
        const normalized: FileDiffDto = {
          file: rawPath,
          path: rawPath,
          status: item.status,
          additions: item.additions,
          deletions: item.deletions,
          diff: item.diff,
          patch: item.patch,
          before: item.before,
          after: item.after
        };
        if (!merged.has(key)) {
          orderedKeys.push(key);
        }
        merged.set(key, normalized);
      }
    }

    for (let i: number = 0; i < toolCardDiffs.length; i++) {
      const toolItem: FileDiffDto = toolCardDiffs[i];
      const rawPath: string = UnifiedDiffParser.resolveDtoPath(toolItem);
      if (rawPath.length === 0) {
        continue;
      }
      const key: string = UnifiedDiffParser.normalizePathKey(rawPath);
      const existing: FileDiffDto | undefined = merged.get(key);
      if (existing === undefined) {
        orderedKeys.push(key);
        merged.set(key, {
          file: rawPath,
          path: rawPath,
          status: toolItem.status,
          additions: toolItem.additions,
          deletions: toolItem.deletions,
          diff: toolItem.diff,
          patch: toolItem.patch,
          before: toolItem.before,
          after: toolItem.after
        });
      } else {
        // 服务端条目优先；若服务端缺少 patch/diff/before/after 则用 ToolCard 补丁补齐
        const serverHasBody: boolean = UnifiedDiffParser.hasDiffBody(existing);
        if (!serverHasBody && UnifiedDiffParser.hasDiffBody(toolItem)) {
          existing.patch = toolItem.patch ?? existing.patch;
          existing.diff = toolItem.diff ?? existing.diff;
          existing.before = toolItem.before ?? existing.before;
          existing.after = toolItem.after ?? existing.after;
        }
        if (existing.additions === undefined && toolItem.additions !== undefined) {
          existing.additions = toolItem.additions;
        }
        if (existing.deletions === undefined && toolItem.deletions !== undefined) {
          existing.deletions = toolItem.deletions;
        }
        if (existing.status === undefined && toolItem.status !== undefined) {
          existing.status = toolItem.status;
        }
      }
    }

    const out: FileDiffDto[] = [];
    for (let i: number = 0; i < orderedKeys.length; i++) {
      const entry: FileDiffDto | undefined = merged.get(orderedKeys[i]);
      if (entry !== undefined) {
        out.push(entry);
      }
    }
    return out;
  }

  /**
   * 将多文件原始 Unified Diff 文本拆分为 FileDiffDto[]（支持标准 `diff --git` 与 `--- / +++` 分段）
   */
  public static parseMultiFilePatch(rawUnifiedDiff: string): ParsedDiffDocument {
    const trimmed: string = rawUnifiedDiff.trim();
    if (trimmed.length === 0) {
      return {
        files: [],
        totalFiles: 0,
        totalAdditions: 0,
        totalDeletions: 0
      };
    }

    const normalizedText: string = rawUnifiedDiff.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
    const rawLines: string[] = normalizedText.split('\n');
    const chunks: string[][] = [];
    let currentChunk: string[] = [];

    for (let i: number = 0; i < rawLines.length; i++) {
      const line: string = rawLines[i];
      const startsGitSection: boolean = line.startsWith('diff --git ');
      const startsBareFileHeader: boolean =
        line.startsWith('--- ') &&
        i + 1 < rawLines.length &&
        rawLines[i + 1].startsWith('+++ ') &&
        currentChunk.length > 0 &&
        !UnifiedDiffParser.chunkOnlyHasPreamble(currentChunk);

      if ((startsGitSection && currentChunk.length > 0) || startsBareFileHeader) {
        chunks.push(currentChunk);
        currentChunk = [];
      }
      currentChunk.push(line);
    }

    if (currentChunk.length > 0) {
      chunks.push(currentChunk);
    }

    const dtos: FileDiffDto[] = [];
    for (let i: number = 0; i < chunks.length; i++) {
      const sectionText: string = chunks[i].join('\n').trim();
      if (sectionText.length === 0) {
        continue;
      }
      const detectedPath: string = UnifiedDiffParser.extractPathFromPatchLines(chunks[i], i + 1);
      dtos.push({
        file: detectedPath,
        path: detectedPath,
        patch: sectionText
      });
    }

    return UnifiedDiffParser.parseFileDiffs(dtos);
  }

  /**
   * 解析 FileDiffDto[] 为结构化 ParsedDiffDocument
   */
  public static parseFileDiffs(diffs: FileDiffDto[]): ParsedDiffDocument {
    const parsedFiles: ParsedDiffFile[] = [];
    let totalAdditions: number = 0;
    let totalDeletions: number = 0;

    for (let i: number = 0; i < diffs.length; i++) {
      const dto: FileDiffDto = diffs[i];
      const rawPath: string = UnifiedDiffParser.resolveDtoPath(dto);
      const safePath: string = rawPath.length > 0 ? rawPath : `file_${i + 1}`;
      const parsed: ParsedDiffFile = UnifiedDiffParser.parseSingleFileDiff(dto, safePath, i);
      parsedFiles.push(parsed);
      totalAdditions += parsed.additions;
      totalDeletions += parsed.deletions;
    }

    // 变更文件超过 8 个时，自动默认折叠超过 200 行的大文件（PRD 第 5.6 节）
    if (parsedFiles.length > AUTO_COLLAPSE_FILE_COUNT_THRESHOLD) {
      for (let i: number = 0; i < parsedFiles.length; i++) {
        if (parsedFiles[i].lines.length > AUTO_COLLAPSE_LINE_COUNT_THRESHOLD) {
          parsedFiles[i].defaultCollapsed = true;
        }
      }
    }

    return {
      files: parsedFiles,
      totalFiles: parsedFiles.length,
      totalAdditions: totalAdditions,
      totalDeletions: totalDeletions
    };
  }

  /**
   * 将 ParsedDiffDocument 拍平为一维 DiffRowItem[]（供 LazyForEach 单层虚拟化渲染）
   */
  public static buildFlatRows(
    doc: ParsedDiffDocument,
    collapsedFiles: Set<string>,
    expandedLargeFiles: Set<string>
  ): DiffRowItem[] {
    const rows: DiffRowItem[] = [];

    for (let fIdx: number = 0; fIdx < doc.files.length; fIdx++) {
      const file: ParsedDiffFile = doc.files[fIdx];
      const isCollapsed: boolean = collapsedFiles.has(file.fileKey);

      rows.push({
        rowKey: `hdr:${file.fileKey}`,
        fileKey: file.fileKey,
        filePath: file.path,
        kind: 'FILE_HEADER',
        prefix: '',
        content: file.path,
        fileStatus: file.status,
        fileAdditions: file.additions,
        fileDeletions: file.deletions,
        fileLineCount: file.lines.length,
        collapsed: isCollapsed,
        rawPatch: file.rawPatch
      });

      if (isCollapsed) {
        continue;
      }

      const shouldTruncate: boolean =
        file.isLargeTruncatable && !expandedLargeFiles.has(file.fileKey);
      const visibleCount: number = shouldTruncate
        ? Math.min(LARGE_FILE_PREVIEW_LINES, file.lines.length)
        : file.lines.length;

      for (let lIdx: number = 0; lIdx < visibleCount; lIdx++) {
        const line: ParsedDiffLine = file.lines[lIdx];
        rows.push({
          rowKey: `ln:${file.fileKey}:${lIdx}`,
          fileKey: file.fileKey,
          filePath: file.path,
          kind: line.kind,
          oldLineNumber: line.oldLineNumber,
          newLineNumber: line.newLineNumber,
          prefix: line.prefix,
          content: line.content
        });
      }

      if (shouldTruncate && file.lines.length > visibleCount) {
        const hiddenCount: number = file.lines.length - visibleCount;
        rows.push({
          rowKey: `trunc:${file.fileKey}`,
          fileKey: file.fileKey,
          filePath: file.path,
          kind: 'TRUNCATE_EXPAND',
          prefix: '',
          content: `已折叠剩余 ${hiddenCount} 行变更，点击展开全文`,
          hiddenLineCount: hiddenCount
        });
      }
    }

    return rows;
  }

  /**
   * 估算可见代码行的最大字符长度，供整页横向同步滚动模式计算内容宽度
   */
  public static estimateMaxCodeLineChars(rows: DiffRowItem[]): number {
    let maxChars: number = 40;
    for (let i: number = 0; i < rows.length; i++) {
      const row: DiffRowItem = rows[i];
      if (
        row.kind === 'ADD' ||
        row.kind === 'DEL' ||
        row.kind === 'CONTEXT' ||
        row.kind === 'HUNK_HEADER'
      ) {
        const len: number = row.content.length;
        if (len > maxChars) {
          maxChars = len;
        }
      }
    }
    return Math.min(maxChars, 260);
  }

  /**
   * 解析 Hunk 头（`@@ -a,b +c,d @@` 或 `@@ -a +c @@`）
   */
  public static parseHunkHeader(line: string): HunkHeaderRange | undefined {
    const match: RegExpMatchArray | null = line.match(/^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@/);
    if (match === null) {
      return undefined;
    }
    const oldStart: number = Number.parseInt(match[1], 10);
    const newStart: number = Number.parseInt(match[2], 10);
    if (Number.isNaN(oldStart) || Number.isNaN(newStart)) {
      return undefined;
    }
    return {
      oldStart: oldStart,
      newStart: newStart
    };
  }

  private static parseSingleFileDiff(
    dto: FileDiffDto,
    filePath: string,
    index: number
  ): ParsedDiffFile {
    const rawPatchCandidate: string = UnifiedDiffParser.pickPatchText(dto);
    let parsedLines: ParsedDiffLine[] = [];
    let countedAdds: number = 0;
    let countedDels: number = 0;
    let detectedStatus: FileDiffStatus | undefined = dto.status;
    let effectiveRawPatch: string = rawPatchCandidate;

    if (rawPatchCandidate.trim().length > 0) {
      const normalizedPatch: string = rawPatchCandidate.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
      const rawLines: string[] = normalizedPatch.split('\n');
      if (detectedStatus === undefined) {
        detectedStatus = UnifiedDiffParser.detectStatusFromHeaderLines(rawLines);
      }

      let inHunk: boolean = false;
      let oldLine: number = 0;
      let newLine: number = 0;
      let sawAnyHunk: boolean = false;

      for (let i: number = 0; i < rawLines.length; i++) {
        const line: string = rawLines[i];
        // 跳过尾随最后一个空行（split('\n') 产生的 EOF 尾部空串）
        if (i === rawLines.length - 1 && line.length === 0) {
          continue;
        }

        if (line.startsWith('@@')) {
          const range: HunkHeaderRange | undefined = UnifiedDiffParser.parseHunkHeader(line);
          if (range !== undefined) {
            sawAnyHunk = true;
            inHunk = true;
            oldLine = range.oldStart;
            newLine = range.newStart;
            parsedLines.push({
              kind: 'HUNK_HEADER',
              prefix: '',
              content: line,
              rawLine: line
            });
            continue;
          }
        }

        if (!inHunk) {
          // 跳过标准文件头元数据行（保留二进制/重命名等关键提示）
          if (
            line.startsWith('diff --git ') ||
            line.startsWith('index ') ||
            line.startsWith('--- ') ||
            line.startsWith('+++ ') ||
            line.startsWith('new file mode ') ||
            line.startsWith('deleted file mode ') ||
            line.startsWith('old mode ') ||
            line.startsWith('new mode ') ||
            line.startsWith('similarity index ')
          ) {
            continue;
          }
          if (line.startsWith('Binary files ') || line.startsWith('GIT binary patch')) {
            parsedLines.push({
              kind: 'META',
              prefix: '',
              content: line,
              rawLine: line
            });
            continue;
          }
          if (line.startsWith('rename from ') || line.startsWith('rename to ')) {
            parsedLines.push({
              kind: 'META',
              prefix: '',
              content: line,
              rawLine: line
            });
            continue;
          }
          continue;
        }

        if (line.startsWith('+')) {
          countedAdds++;
          parsedLines.push({
            kind: 'ADD',
            newLineNumber: newLine,
            prefix: '+',
            content: line.slice(1),
            rawLine: line
          });
          newLine++;
        } else if (line.startsWith('-')) {
          countedDels++;
          parsedLines.push({
            kind: 'DEL',
            oldLineNumber: oldLine,
            prefix: '-',
            content: line.slice(1),
            rawLine: line
          });
          oldLine++;
        } else if (line.startsWith(' ')) {
          parsedLines.push({
            kind: 'CONTEXT',
            oldLineNumber: oldLine,
            newLineNumber: newLine,
            prefix: ' ',
            content: line.slice(1),
            rawLine: line
          });
          oldLine++;
          newLine++;
        } else if (line.startsWith('\\')) {
          parsedLines.push({
            kind: 'META',
            prefix: '',
            content: line,
            rawLine: line
          });
        } else if (line.length === 0) {
          // 部分服务端省略空上下文行的前导空格，按空 CONTEXT 行处理保持行号对齐
          parsedLines.push({
            kind: 'CONTEXT',
            oldLineNumber: oldLine,
            newLineNumber: newLine,
            prefix: ' ',
            content: '',
            rawLine: ' '
          });
          oldLine++;
          newLine++;
        } else {
          // 非标准前缀兜底为 META，绝不崩溃或静默丢行
          parsedLines.push({
            kind: 'META',
            prefix: '',
            content: line,
            rawLine: line
          });
        }
      }

      // 异常格式补丁（不含任何合法 @@ hunk 且未生成行）安全兜底展示原文
      if (!sawAnyHunk && parsedLines.length === 0) {
        for (let i: number = 0; i < rawLines.length; i++) {
          const fallbackLine: string = rawLines[i];
          if (i === rawLines.length - 1 && fallbackLine.length === 0) {
            continue;
          }
          parsedLines.push({
            kind: 'META',
            prefix: '',
            content: fallbackLine,
            rawLine: fallbackLine
          });
        }
      }
    } else if (dto.before !== undefined || dto.after !== undefined) {
      // before / after 全文降级生成 Unified Diff
      const synth = UnifiedDiffParser.buildLinesFromBeforeAfter(filePath, dto.before ?? '', dto.after ?? '');
      parsedLines = synth.lines;
      countedAdds = synth.additions;
      countedDels = synth.deletions;
      effectiveRawPatch = synth.rawPatch;
      if (detectedStatus === undefined) {
        if ((dto.before ?? '').length === 0 && (dto.after ?? '').length > 0) {
          detectedStatus = 'added';
        } else if ((dto.before ?? '').length > 0 && (dto.after ?? '').length === 0) {
          detectedStatus = 'deleted';
        } else {
          detectedStatus = 'modified';
        }
      }
    } else {
      parsedLines.push({
        kind: 'META',
        prefix: '',
        content: '该文件暂无可展示的行级补丁内容',
        rawLine: ''
      });
    }

    const finalAdditions: number = countedAdds > 0 ? countedAdds : Math.max(0, dto.additions ?? 0);
    const finalDeletions: number = countedDels > 0 ? countedDels : Math.max(0, dto.deletions ?? 0);
    const finalStatus: FileDiffStatus = detectedStatus ??
      (finalAdditions > 0 && finalDeletions === 0 && dto.before === '' ? 'added' : 'modified');

    const pathParts = UnifiedDiffParser.splitDisplayPath(filePath);
    const fileKey: string = `file_${index}_${UnifiedDiffParser.normalizePathKey(filePath)}`;

    return {
      fileKey: fileKey,
      path: filePath,
      displayName: pathParts.fileName,
      directoryPath: pathParts.directory,
      status: finalStatus,
      additions: finalAdditions,
      deletions: finalDeletions,
      lines: parsedLines,
      rawPatch: effectiveRawPatch,
      defaultCollapsed: false,
      isLargeTruncatable: parsedLines.length > LARGE_FILE_TRUNCATE_THRESHOLD
    };
  }

  private static buildLinesFromBeforeAfter(
    filePath: string,
    before: string,
    after: string
  ): SyntheticDiffResult {
    const beforeLines: string[] = before.length === 0
      ? []
      : before.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    const afterLines: string[] = after.length === 0
      ? []
      : after.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');

    if (beforeLines.length === 0 && afterLines.length === 0) {
      return {
        lines: [{
          kind: 'META',
          prefix: '',
          content: '文件内容无实质行级差异',
          rawLine: ''
        }],
        additions: 0,
        deletions: 0,
        rawPatch: ''
      };
    }

    // 剥离共同前后缀，保留最多 3 行上下文，使 before/after 降级补丁紧凑易读
    let prefixLen: number = 0;
    const minLen: number = Math.min(beforeLines.length, afterLines.length);
    while (prefixLen < minLen && beforeLines[prefixLen] === afterLines[prefixLen]) {
      prefixLen++;
    }

    let suffixLen: number = 0;
    while (
      suffixLen < (minLen - prefixLen) &&
      beforeLines[beforeLines.length - 1 - suffixLen] === afterLines[afterLines.length - 1 - suffixLen]
    ) {
      suffixLen++;
    }

    const delEnd: number = beforeLines.length - suffixLen;
    const addEnd: number = afterLines.length - suffixLen;

    if (prefixLen === delEnd && prefixLen === addEnd) {
      return {
        lines: [{
          kind: 'META',
          prefix: '',
          content: '文件内容无实质行级差异',
          rawLine: ''
        }],
        additions: 0,
        deletions: 0,
        rawPatch: ''
      };
    }

    const contextBeforeStart: number = Math.max(0, prefixLen - 3);
    const contextAfterCount: number = Math.min(3, suffixLen);
    const oldStart: number = beforeLines.length === 0 ? 0 : contextBeforeStart + 1;
    const newStart: number = afterLines.length === 0 ? 0 : contextBeforeStart + 1;
    const oldCount: number = (delEnd - contextBeforeStart) + contextAfterCount;
    const newCount: number = (addEnd - contextBeforeStart) + contextAfterCount;
    const hunkHeader: string = `@@ -${oldStart},${oldCount} +${newStart},${newCount} @@`;

    const lines: ParsedDiffLine[] = [];
    const patchLines: string[] = [
      `--- ${beforeLines.length === 0 ? '/dev/null' : `a/${filePath}`}`,
      `+++ ${afterLines.length === 0 ? '/dev/null' : `b/${filePath}`}`,
      hunkHeader
    ];

    lines.push({
      kind: 'HUNK_HEADER',
      prefix: '',
      content: hunkHeader,
      rawLine: hunkHeader
    });

    let curOld: number = oldStart;
    let curNew: number = newStart;
    for (let i: number = contextBeforeStart; i < prefixLen; i++) {
      const txt: string = beforeLines[i];
      lines.push({
        kind: 'CONTEXT',
        oldLineNumber: curOld,
        newLineNumber: curNew,
        prefix: ' ',
        content: txt,
        rawLine: ` ${txt}`
      });
      patchLines.push(` ${txt}`);
      curOld++;
      curNew++;
    }

    let deletions: number = 0;
    for (let i: number = prefixLen; i < delEnd; i++) {
      const txt: string = beforeLines[i];
      lines.push({
        kind: 'DEL',
        oldLineNumber: curOld,
        prefix: '-',
        content: txt,
        rawLine: `-${txt}`
      });
      patchLines.push(`-${txt}`);
      curOld++;
      deletions++;
    }

    let additions: number = 0;
    for (let i: number = prefixLen; i < addEnd; i++) {
      const txt: string = afterLines[i];
      lines.push({
        kind: 'ADD',
        newLineNumber: curNew,
        prefix: '+',
        content: txt,
        rawLine: `+${txt}`
      });
      patchLines.push(`+${txt}`);
      curNew++;
      additions++;
    }

    for (let i: number = 0; i < contextAfterCount; i++) {
      const txt: string = beforeLines[delEnd + i];
      lines.push({
        kind: 'CONTEXT',
        oldLineNumber: curOld,
        newLineNumber: curNew,
        prefix: ' ',
        content: txt,
        rawLine: ` ${txt}`
      });
      patchLines.push(` ${txt}`);
      curOld++;
      curNew++;
    }

    return {
      lines: lines,
      additions: additions,
      deletions: deletions,
      rawPatch: patchLines.join('\n')
    };
  }

  private static mergeCandidateIntoMap(
    map: Map<string, FileDiffDto>,
    orderedKeys: string[],
    candidate: FileDiffDto
  ): void {
    const rawPath: string = UnifiedDiffParser.resolveDtoPath(candidate);
    if (rawPath.length === 0) {
      return;
    }
    const key: string = UnifiedDiffParser.normalizePathKey(rawPath);
    const existing: FileDiffDto | undefined = map.get(key);
    if (existing === undefined) {
      orderedKeys.push(key);
      map.set(key, candidate);
      return;
    }

    // 同一文件在同一会话内多次被编辑时，按时间顺序拼接补丁或覆盖为更完整的内容
    const existingPatch: string = UnifiedDiffParser.pickPatchText(existing);
    const incomingPatch: string = UnifiedDiffParser.pickPatchText(candidate);
    if (incomingPatch.length > 0) {
      existing.patch = existingPatch.length > 0 && existingPatch !== incomingPatch
        ? `${existingPatch}\n${incomingPatch}`
        : incomingPatch;
    } else if (candidate.after !== undefined || candidate.before !== undefined) {
      if (existing.before === undefined && candidate.before !== undefined) {
        existing.before = candidate.before;
      }
      if (candidate.after !== undefined) {
        existing.after = candidate.after;
      }
    }

    if (candidate.additions !== undefined) {
      existing.additions = (existing.additions ?? 0) + candidate.additions;
    }
    if (candidate.deletions !== undefined) {
      existing.deletions = (existing.deletions ?? 0) + candidate.deletions;
    }
    if (existing.status === undefined && candidate.status !== undefined) {
      existing.status = candidate.status;
    }
  }

  private static tryExtractDiffFromToolInput(
    lowerTool: string,
    toolInputJson: string,
    toolSummary: string
  ): FileDiffDto | undefined {
    if (toolInputJson.trim().length === 0) {
      return undefined;
    }
    try {
      const parsed: ToolWriteInputSnippet = JSON.parse(toolInputJson) as ToolWriteInputSnippet;
      const pathVal: string =
        (typeof parsed.path === 'string' && parsed.path.trim().length > 0) ? parsed.path.trim()
          : ((typeof parsed.filePath === 'string' && parsed.filePath.trim().length > 0) ? parsed.filePath.trim()
            : ((typeof parsed.file_path === 'string' && parsed.file_path.trim().length > 0) ? parsed.file_path.trim()
              : ((typeof parsed.file === 'string' && parsed.file.trim().length > 0) ? parsed.file.trim()
                : toolSummary.trim())));
      if (pathVal.length === 0) {
        return undefined;
      }

      if (lowerTool === 'write' && typeof parsed.content === 'string') {
        return {
          file: pathVal,
          path: pathVal,
          status: 'added',
          before: '',
          after: parsed.content
        };
      }

      const oldStr: string | undefined = typeof parsed.oldString === 'string'
        ? parsed.oldString
        : (typeof parsed.old_string === 'string' ? parsed.old_string : undefined);
      const newStr: string | undefined = typeof parsed.newString === 'string'
        ? parsed.newString
        : (typeof parsed.new_string === 'string' ? parsed.new_string : undefined);
      if (oldStr !== undefined || newStr !== undefined) {
        return {
          file: pathVal,
          path: pathVal,
          status: 'modified',
          before: oldStr ?? '',
          after: newStr ?? ''
        };
      }
    } catch {
      // 忽略非 JSON 工具入参
    }
    return undefined;
  }

  private static inferStatusFromToolAndPatch(
    lowerTool: string,
    patch?: string,
    additions?: number,
    deletions?: number
  ): FileDiffStatus {
    if (patch !== undefined && patch.trim().length > 0) {
      const detected: FileDiffStatus | undefined = UnifiedDiffParser.detectStatusFromHeaderLines(
        patch.replace(/\r\n/g, '\n').split('\n')
      );
      if (detected !== undefined) {
        return detected;
      }
    }
    if (lowerTool === 'write' && (deletions === undefined || deletions === 0) && (additions === undefined || additions > 0)) {
      return 'added';
    }
    return 'modified';
  }

  private static detectStatusFromHeaderLines(lines: string[]): FileDiffStatus | undefined {
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.startsWith('@@')) {
        break;
      }
      if (line.startsWith('new file mode ') || line === '--- /dev/null') {
        return 'added';
      }
      if (line.startsWith('deleted file mode ') || line === '+++ /dev/null') {
        return 'deleted';
      }
      if (line.startsWith('rename from ') || line.startsWith('rename to ')) {
        return 'renamed';
      }
    }
    return undefined;
  }

  private static extractPathFromPatchLines(lines: string[], fallbackIndex: number): string {
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.startsWith('+++ ')) {
        const cleaned: string = UnifiedDiffParser.stripDiffPathPrefix(line.slice(4));
        if (cleaned.length > 0 && cleaned !== '/dev/null') {
          return cleaned;
        }
      }
    }
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.startsWith('--- ')) {
        const cleaned: string = UnifiedDiffParser.stripDiffPathPrefix(line.slice(4));
        if (cleaned.length > 0 && cleaned !== '/dev/null') {
          return cleaned;
        }
      }
    }
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.startsWith('diff --git ')) {
        const parts: string[] = line.slice('diff --git '.length).trim().split(' ');
        if (parts.length >= 2) {
          const cleaned: string = UnifiedDiffParser.stripDiffPathPrefix(parts[parts.length - 1]);
          if (cleaned.length > 0) {
            return cleaned;
          }
        }
      }
    }
    return `file_${fallbackIndex}`;
  }

  private static stripDiffPathPrefix(raw: string): string {
    const tabIdx: number = raw.indexOf('\t');
    let path: string = (tabIdx >= 0 ? raw.slice(0, tabIdx) : raw).trim();
    if (path.startsWith('"') && path.endsWith('"') && path.length >= 2) {
      path = path.slice(1, path.length - 1);
    }
    if (path.startsWith('a/') || path.startsWith('b/')) {
      return path.slice(2);
    }
    return path;
  }

  private static chunkOnlyHasPreamble(lines: string[]): boolean {
    for (let i: number = 0; i < lines.length; i++) {
      const l: string = lines[i];
      if (
        !l.startsWith('diff --git ') &&
        !l.startsWith('index ') &&
        !l.startsWith('new file mode ') &&
        !l.startsWith('deleted file mode ') &&
        !l.startsWith('old mode ') &&
        !l.startsWith('new mode ') &&
        !l.startsWith('similarity index ') &&
        !l.startsWith('rename from ') &&
        !l.startsWith('rename to ')
      ) {
        return false;
      }
    }
    return true;
  }

  private static pickPatchText(dto: FileDiffDto): string {
    if (typeof dto.patch === 'string' && dto.patch.trim().length > 0) {
      return dto.patch;
    }
    if (typeof dto.diff === 'string' && dto.diff.trim().length > 0) {
      return dto.diff;
    }
    return '';
  }

  private static hasDiffBody(dto: FileDiffDto): boolean {
    return (
      UnifiedDiffParser.pickPatchText(dto).length > 0 ||
      dto.before !== undefined ||
      dto.after !== undefined
    );
  }

  private static resolveDtoPath(dto: FileDiffDto): string {
    if (typeof dto.path === 'string' && dto.path.trim().length > 0) {
      return dto.path.trim();
    }
    if (typeof dto.file === 'string' && dto.file.trim().length > 0) {
      return dto.file.trim();
    }
    return '';
  }

  private static normalizePathKey(rawPath: string): string {
    let normalized: string = rawPath.trim().replace(/\\/g, '/');
    while (normalized.startsWith('./')) {
      normalized = normalized.slice(2);
    }
    return normalized;
  }

  private static splitDisplayPath(rawPath: string): DisplayPathParts {
    const normalized: string = rawPath.replace(/\\/g, '/');
    const lastSlash: number = normalized.lastIndexOf('/');
    if (lastSlash < 0) {
      return { fileName: normalized, directory: '' };
    }
    return {
      fileName: normalized.slice(lastSlash + 1),
      directory: normalized.slice(0, lastSlash)
    };
  }
}
