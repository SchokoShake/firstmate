import { expect, test } from 'claude-code/testing'

const ROWS = [
  { component: 'ToolUse', props: { tool_use_id: 't', tool: 'Bash', input: { command: 'ls' }, isRunning: false, isErrored: false, isInterrupted: false } },
  { component: 'UserMessage', props: { text: 'Stop hook feedback', origin: { kind: 'task-notification' }, isExpanded: false } },
  { component: 'AssistantMessage', props: { text: 'Captain, shipshape.', isFirstOfReply: true } },
  { component: 'AssistantMessage', props: { text: 'Captain, shipshape. Also, the PR is ready.', isFirstOfReply: true } },
] as const

const WINDOWS = {
  'the main window shows only the news': { files: ['/.git/HEAD'], drawn: [false, false, false, true] },
  "a worker's window keeps every row": { files: [], drawn: [true, true, true, true] },
  "a second mate's window keeps every row": { files: ['/.git/HEAD', '/.fm-secondmate-home'], drawn: [true, true, true, true] },
}

for (const [name, { files, drawn }] of Object.entries(WINDOWS)) {
  test(name, async ($, on) => {
    on('fs.exists', (_, e) => ({ value: files.some(file => e.path.endsWith(file)) }))
    on('ui.render', ($, e) => $.ui.resolve(e).Text({ children: 'engine' }))

    const seen = []
    for (const [i, row] of ROWS.entries()) {
      const ui = await $.ui.mount({ ...row, plugin: 'quiet-chat', surface: 'terminal', requestId: `row-${i}` })
      seen.push((await ui.find({ type: 'Text', text: 'engine' })) !== undefined)
      await ui.unmount()
    }
    expect(seen).toEqual(drawn)
  })
}
