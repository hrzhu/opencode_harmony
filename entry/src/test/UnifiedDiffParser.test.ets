import { describe, it, expect } from '@ohos/hypium';
import { FileDiffDto } from 'core_model';
import { MarkdownBlockItem } from '../main/ets/feature_chat/markdown/MarkdownModel';
import {
  DiffRowItem,
  LARGE_FILE_PREVIEW_LINES,
  ParsedDiffDocument,
  ParsedDiffFile,
  UnifiedDiffParser
} from '../main/ets/feature_diff/parser/UnifiedDiffParser';

export default function unifiedDiffParserTest(): void {
  describe('UnifiedDiffParserTest', () => {
    it('parses_multi_file_and_multi_hunk_unified_diff_with_exact_line_numbers', 0, () => {
      const multiFilePatch: string = [
        'diff --git a/src/app.ets b/src/app.ets',
        'index 1111111..2222222 100644',
        '--- a/src/app.ets',
        '+++ b/src/app.ets',
        '@@ -10,4 +10,5 @@ function init() {',
        ' const a = 1;',
        '-const b = 2;',
        '+const b = 20;',
        '+const c = 30;',
        ' return a + b;',
        '@@ -40,3 +41,2 @@ function dispose() {',
        ' cleanup();',
        '-legacyReset();',
        ' done();',
        'diff --git a/src/newFile.ets b/src/newFile.ets',
        'new file mode 100644',
        '--- /dev/null',
        '+++ b/src/newFile.ets',
        '@@ -0,0 +1,2 @@',
        '+export const VERSION = 1;',
        '+export const NAME = "Opencode Remote";',
        '\\ No newline at end of file'
      ].join('\n');

      const doc: ParsedDiffDocument = UnifiedDiffParser.parseMultiFilePatch(multiFilePatch);
      expect(doc.totalFiles).assertEqual(2);
      expect(doc.totalAdditions).assertEqual(4);
      expect(doc.totalDeletions).assertEqual(2);

      const first: ParsedDiffFile = doc.files[0];
      expect(first.path).assertEqual('src/app.ets');
      expect(first.status).assertEqual('modified');
      expect(first.additions).assertEqual(2);
      expect(first.deletions).assertEqual(2);

      // 验证第 1 个 hunk 的旧/新行号计算
      expect(first.lines[0].kind).assertEqual('HUNK_HEADER');
      expect(first.lines[1].kind).assertEqual('CONTEXT');
      expect(first.lines[1].oldLineNumber).assertEqual(10);
      expect(first.lines[1].newLineNumber).assertEqual(10);

      expect(first.lines[2].kind).assertEqual('DEL');
      expect(first.lines[2].oldLineNumber).assertEqual(11);
      expect(first.lines[2].newLineNumber === undefined).assertTrue();
      expect(first.lines[2].content).assertEqual('const b = 2;');

      expect(first.lines[3].kind).assertEqual('ADD');
      expect(first.lines[3].oldLineNumber === undefined).assertTrue();
      expect(first.lines[3].newLineNumber).assertEqual(11);
      expect(first.lines[3].content).assertEqual('const b = 20;');

      expect(first.lines[4].kind).assertEqual('ADD');
      expect(first.lines[4].newLineNumber).assertEqual(12);

      expect(first.lines[5].kind).assertEqual('CONTEXT');
      expect(first.lines[5].oldLineNumber).assertEqual(12);
      expect(first.lines[5].newLineNumber).assertEqual(13);

      // 验证第 2 个 hunk 起始行号与删行递增
      expect(first.lines[6].kind).assertEqual('HUNK_HEADER');
      expect(first.lines[7].kind).assertEqual('CONTEXT');
      expect(first.lines[7].oldLineNumber).assertEqual(40);
      expect(first.lines[7].newLineNumber).assertEqual(41);
      expect(first.lines[8].kind).assertEqual('DEL');
      expect(first.lines[8].oldLineNumber).assertEqual(41);
      expect(first.lines[9].kind).assertEqual('CONTEXT');
      expect(first.lines[9].oldLineNumber).assertEqual(42);
      expect(first.lines[9].newLineNumber).assertEqual(42);

      // 验证第 2 个新建文件与 META 尾注
      const second: ParsedDiffFile = doc.files[1];
      expect(second.path).assertEqual('src/newFile.ets');
      expect(second.status).assertEqual('added');
      expect(second.additions).assertEqual(2);
      expect(second.deletions).assertEqual(0);
      expect(second.lines[3].kind).assertEqual('META');
      expect(second.lines[3].content).assertEqual('\\ No newline at end of file');
    });

    it('falls_back_gracefully_on_empty_and_malformed_patches', 0, () => {
      const emptyDoc: ParsedDiffDocument = UnifiedDiffParser.parseMultiFilePatch('   \n  ');
      expect(emptyDoc.totalFiles).assertEqual(0);
      expect(emptyDoc.files.length).assertEqual(0);

      const dtos: FileDiffDto[] = [
        {
          file: 'docs/empty.md',
          patch: ''
        },
        {
          file: 'docs/malformed.txt',
          patch: 'not a valid unified diff\njust raw text without hunk header'
        }
      ];

      const doc: ParsedDiffDocument = UnifiedDiffParser.parseFileDiffs(dtos);
      expect(doc.totalFiles).assertEqual(2);
      expect(doc.files[0].lines.length).assertEqual(1);
      expect(doc.files[0].lines[0].kind).assertEqual('META');

      expect(doc.files[1].lines.length).assertEqual(2);
      expect(doc.files[1].lines[0].kind).assertEqual('META');
      expect(doc.files[1].lines[0].content).assertEqual('not a valid unified diff');
      expect(doc.files[1].lines[1].content).assertEqual('just raw text without hunk header');
    });

    it('synthesizes_diff_from_before_and_after_when_patch_missing', 0, () => {
      const dtos: FileDiffDto[] = [
        {
          file: 'src/config.ts',
          before: 'line1\nline2\noldValue\nline4',
          after: 'line1\nline2\nnewValueA\nnewValueB\nline4'
        }
      ];

      const doc: ParsedDiffDocument = UnifiedDiffParser.parseFileDiffs(dtos);
      expect(doc.totalFiles).assertEqual(1);
      expect(doc.files[0].status).assertEqual('modified');
      expect(doc.files[0].additions).assertEqual(2);
      expect(doc.files[0].deletions).assertEqual(1);
      expect(doc.files[0].rawPatch.indexOf('@@ -1,4 +1,5 @@') >= 0).assertTrue();
    });

    it('extracts_from_tool_cards_and_merges_with_server_diffs', 0, () => {
      const editBlock: MarkdownBlockItem = new MarkdownBlockItem('blk_1', 'msg_1', 'msg_1:tool:c1', 'TOOL_CARD');
      editBlock.toolName = 'edit';
      editBlock.toolFiles = [
        {
          path: 'entry/src/main/ets/pages/DiffPage.ets',
          additions: 2,
          deletions: 1,
          patch: '@@ -1,2 +1,3 @@\n line1\n-old\n+new1\n+new2'
        }
      ];

      const writeBlock: MarkdownBlockItem = new MarkdownBlockItem('blk_2', 'msg_1', 'msg_1:tool:c2', 'TOOL_CARD');
      writeBlock.toolName = 'write';
      writeBlock.toolInputJson = JSON.stringify({
        path: 'entry/src/main/ets/NewHelper.ets',
        content: 'export const x = 1;\nexport const y = 2;'
      });

      const toolDiffs: FileDiffDto[] = UnifiedDiffParser.extractDiffsFromTranscriptBlocks([editBlock, writeBlock]);
      expect(toolDiffs.length).assertEqual(2);

      // 服务端仅返回其中 1 个文件且缺少 patch，融合时应保留服务端条目并从 ToolCard 补全 patch，同时保留另一文件
      const serverDiffs: FileDiffDto[] = [
        {
          file: './entry/src/main/ets/pages/DiffPage.ets',
          status: 'modified',
          additions: 2,
          deletions: 1
        }
      ];

      const merged: FileDiffDto[] = UnifiedDiffParser.mergeDiffSources(serverDiffs, toolDiffs);
      expect(merged.length).assertEqual(2);
      expect((merged[0].patch ?? '').indexOf('+new2') >= 0).assertTrue();
      expect(merged[1].file).assertEqual('entry/src/main/ets/NewHelper.ets');

      // 服务端 404 降级（serverDiffs 为 undefined）时应完整保留 ToolCard 补丁
      const degraded: FileDiffDto[] = UnifiedDiffParser.mergeDiffSources(undefined, toolDiffs);
      expect(degraded.length).assertEqual(2);
    });

    it('applies_large_file_auto_collapse_and_truncation_with_expand_toggle', 0, () => {
      // 构造 9 个文件（> 8），其中第 1 个文件超过 3050 行
      const hugePatchLines: string[] = ['@@ -1,0 +1,3050 @@'];
      for (let i: number = 1; i <= 3050; i++) {
        hugePatchLines.push(`+const line_${i} = ${i};`);
      }

      const dtos: FileDiffDto[] = [
        {
          file: 'src/huge.ets',
          patch: hugePatchLines.join('\n')
        }
      ];
      for (let i: number = 2; i <= 9; i++) {
        dtos.push({
          file: `src/small_${i}.ets`,
          patch: `@@ -1,1 +1,1 @@\n-old${i}\n+new${i}`
        });
      }

      const doc: ParsedDiffDocument = UnifiedDiffParser.parseFileDiffs(dtos);
      expect(doc.totalFiles).assertEqual(9);
      expect(doc.files[0].defaultCollapsed).assertTrue();
      expect(doc.files[0].isLargeTruncatable).assertTrue();
      expect(doc.files[1].defaultCollapsed).assertFalse();

      // 展开超大文件但未点击“展开全文”时应截断至前 300 行 + 1 条 TRUNCATE_EXPAND 行
      const truncatedRows: DiffRowItem[] = UnifiedDiffParser.buildFlatRows(
        doc,
        new Set<string>(),
        new Set<string>()
      );
      let hugeCodeRowCount: number = 0;
      let hasTruncateExpand: boolean = false;
      for (let i: number = 0; i < truncatedRows.length; i++) {
        if (truncatedRows[i].fileKey === doc.files[0].fileKey) {
          if (truncatedRows[i].kind === 'TRUNCATE_EXPAND') {
            hasTruncateExpand = true;
          } else if (truncatedRows[i].kind !== 'FILE_HEADER') {
            hugeCodeRowCount++;
          }
        }
      }
      expect(hugeCodeRowCount).assertEqual(LARGE_FILE_PREVIEW_LINES);
      expect(hasTruncateExpand).assertTrue();

      // 加入 expandedLargeFiles 后应完整展示全部 3051 行（1 hunk header + 3050 adds）
      const expandedRows: DiffRowItem[] = UnifiedDiffParser.buildFlatRows(
        doc,
        new Set<string>(),
        new Set<string>([doc.files[0].fileKey])
      );
      let fullHugeRowCount: number = 0;
      for (let i: number = 0; i < expandedRows.length; i++) {
        if (expandedRows[i].fileKey === doc.files[0].fileKey && expandedRows[i].kind !== 'FILE_HEADER') {
          fullHugeRowCount++;
        }
      }
      expect(fullHugeRowCount).assertEqual(3051);
    });
  });
}
