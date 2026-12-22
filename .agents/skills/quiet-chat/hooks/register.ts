import type { EngineInterface, Register, RenderInput } from 'claude-code'

const NO_NEWS = /^\s*Captain, shipshape\.\s*$/

let mainWindow: Promise<boolean> | undefined

// Firstmate reads the windows of workers and second mates, so those keep every row:
// a worktree's .git is a file, and a second mate's home carries its marker.
function isMainWindow($: EngineInterface): Promise<boolean> {
  const home = `${$.plugin.root}/../../..`
  mainWindow ??= $.fs.exists(`${home}/.git/HEAD`).then(async isMainCopy =>
    isMainCopy && !(await $.fs.exists(`${home}/.fm-secondmate-home`)))
  return mainWindow
}

// Ctrl+O draws a row with isExpanded.
function isNoise(e: RenderInput): boolean {
  switch (e.component) {
    case 'ToolUse':
    case 'ToolResult':
    case 'ToolGroup':
    case 'TurnDuration':
      return !e.props.isExpanded
    case 'ToolProgress':
      return true
    case 'UserMessage':
      return e.props.origin.kind === 'task-notification' && !e.props.isExpanded
    case 'AssistantMessage':
      return NO_NEWS.test(e.props.text)
    default:
      return false
  }
}

export const register: Register = on => {
  on('ui.render', async ($, e, next) => {
    if (!isNoise(e) || !(await isMainWindow($))) return next(e)
    const { Box } = $.ui.resolve(e)
    return Box({ display: 'none' })
  })
}
