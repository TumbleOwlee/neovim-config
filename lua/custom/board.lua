-- Follows the ferrule task board (`.ferrule/state.db`) on the status line and the window bar. `ferrule board dump`
-- prints every run with its cards, its events and the stop waiting on the user, and is run again whenever ferrule
-- writes to the database. The board is never written from here
local M = {}

local group = vim.api.nvim_create_augroup('board', { clear = true })

local state = {
    root = nil, -- the `.ferrule` directory of the directory nvim runs in, nil without one
    watcher = nil,
    timer = nil,
    loading = false, -- a dump is running
    pending = false, -- the board changed while a dump was running
    error = nil, -- the last failure reported, so it is reported once
    all = {}, -- every run of the board as { slug, parent, stages, waiting }
    runs = {}, -- the runs shown: all of them, or the focused one
    winbar = '', -- the steps of the followed run, shown above every file window
    focus = nil, -- slug of the only run this session shows, nil for all runs
    announced = {}, -- slug -> `at` of the stop last announced
    seen = {}, -- slug -> `at` of the stop whose files were opened from here
}

local function notify(msg, level)
    vim.notify(msg, level or vim.log.levels.INFO, { title = 'Task board' })
end

local function is_set(value)
    return value ~= nil and value ~= ''
end

------------------------------------------------------------------------------------------------------------------------
-- Runs
------------------------------------------------------------------------------------------------------------------------

-- A run of the dump as { slug, parent, stages, waiting }, the stages in the order of their number
local function to_run(r)
    local function card(c)
        return { id = c.id, label = c.stage, state = c.state, fields = c.fields or {} }
    end
    local run = { slug = r.slug, parent = card(r.card or {}), stages = {} }
    for _, c in ipairs(r.stages or {}) do
        if c.stage then
            table.insert(run.stages, card(c))
        end
    end
    table.sort(run.stages, function(a, b)
        local kind_a, kind_b = a.label:sub(1, 1), b.label:sub(1, 1)
        if kind_a ~= kind_b then
            return kind_a < kind_b
        end
        return (tonumber(a.label:sub(2)) or 0) < (tonumber(b.label:sub(2)) or 0)
    end)
    for _, e in ipairs(r.events or {}) do
        -- The pull request left its draft state
        if e.name == 'pr' and e.value == 'ready' then
            run.parent.ready = true
        end
    end
    local w = r.waiting
    if w and w.at then
        local files = w.files or {}
        local names = table.concat(vim.tbl_map(vim.fs.basename, files), ', ')
        run.waiting = {
            kind = w.kind,
            gate = w.gate,
            at = w.at,
            files = files,
            name = names ~= '' and names or w.gate or w.kind,
        }
    end
    return run
end

-- The stop of a run that waits on the user, nil once its files were opened from here
local function waiting(run)
    local w = run.waiting
    if w and state.seen[run.slug] ~= w.at then
        return w
    end
end

-- The shown runs with a stop waiting on the user
local function waits()
    return vim.tbl_filter(waiting, state.runs)
end

local function apply_focus()
    state.runs = vim.tbl_filter(function(run)
        return not state.focus or run.slug == state.focus
    end, state.all)
end

------------------------------------------------------------------------------------------------------------------------
-- Steps
------------------------------------------------------------------------------------------------------------------------

-- Colors of the steps by status, taken from the colorscheme
local function step_colors()
    local function color(name, attr, fallback)
        return vim.api.nvim_get_hl(0, { name = name, link = false })[attr] or fallback
    end
    return {
        open = color('Normal', 'fg', 0xd0d0d0),
        inprogress = color('DiagnosticOk', 'fg', 0x98c379),
        inreview = color('DiagnosticWarn', 'fg', 0xe5c07b),
        approval = color('DiagnosticError', 'fg', 0xe06c75),
        done = color('Comment', 'fg', 0x7f848e),
        text = color('Normal', 'bg', 0x1e1e1e),
        bar = vim.api.nvim_get_hl(0, { name = 'WinBar', link = false }).bg,
    }
end

-- Mix a color with another one, `ratio` being the share of the other
local function blend(color, other, ratio)
    local result = 0
    for shift = 16, 0, -8 do
        local c, o = bit.band(bit.rshift(color, shift), 0xff), bit.band(bit.rshift(other, shift), 0xff)
        result = result + bit.lshift(math.floor(c + (o - c) * ratio + 0.5), shift)
    end
    return result
end

-- The highlight group for a foreground on a background, created when first used
local function step_hl(fg, bg, bold)
    local name = ('BoardStep_%06x_%s'):format(fg, bg and ('%06x'):format(bg) or 'none')
    vim.api.nvim_set_hl(0, name, { fg = fg, bg = bg, bold = bold })
    return name
end

-- The steps of a run as { label, status }, the status being a card state or `approval`. A feature run goes from its
-- brief over the architecture and the plan to its stages and pull request; a request run (`/fe-request`) ends with
-- its issue. A run whose brief was skipped has no brief step
local function steps(run)
    local parent = run.parent
    local f = parent.fields
    local planned = is_set(f.gate2)
    local brief_done = is_set(f.gate1) and f.gate1 ~= 'skipped'
    local brief_skipped = f.gate1 == 'skipped' or (planned and not is_set(f.gate1))
    local brief_settled = brief_done or brief_skipped

    local list, by_gate, by_file = {}, {}, {}
    local function add(label, status)
        table.insert(list, { label = label, status = status })
        return list[#list]
    end
    local function files(step, names)
        for _, name in ipairs(names) do
            by_file[name] = step
        end
    end

    if not brief_skipped then
        local brief = add('Brief', brief_done and 'done' or 'inprogress')
        by_gate.gate1 = brief
        files(brief, { 'spec-diff.md', 'request.md' })
    end

    local reviewing, plan, review = {}, nil, nil
    if f.kind == 'request' then
        local issue = add('Issue', is_set(f.issue) and 'done' or brief_settled and 'inprogress' or 'open')
        files(issue, { 'issue.md', 'issue-spec.md', 'issue-comment.md', 'split-issue.md' })
    else
        local arch_done = is_set(f.arch) or planned
        local arch = add('Arch', arch_done and 'done' or brief_settled and 'inprogress' or 'open')
        by_gate.arch, by_gate.epic = arch, arch
        files(arch, {
            'architecture.md',
            'architecture.summary.md',
            'check-comprehension.md',
            'check-zoom-out.md',
            'epic.md',
            'slices.md',
            'slice-line.md',
        })
        -- Approving the plan files the tracking issue, so the issue has no step of its own
        plan = add('Plan', planned and 'done' or arch_done and 'inprogress' or 'open')
        by_gate.gate2, by_gate.replan = plan, plan
        files(plan, { 'plan.md', 'plan.summary.md', 'plan.prev.md', 'issue.md', 'issue-spec.md' })

        local stages, done = 0, 0
        for _, card in ipairs(run.stages) do
            if card.label:sub(1, 1) == 's' then
                local step = add(is_set(card.fields.title) and card.fields.title or card.label, card.state)
                stages = stages + 1
                done = done + (card.state == 'done' and 1 or 0)
                if card.state == 'inreview' then
                    table.insert(reviewing, step)
                end
            end
        end
        local merged = parent.state == 'done'
        local ready = parent.ready or is_set(f.gate4)
        local implemented = stages > 0 and done == stages
        review = add('Review', (ready or merged) and 'done' or implemented and 'inreview' or 'open')
        local pr = add('PR', merged and 'done' or ready and 'inprogress' or 'open')
        by_gate.gate4 = pr
        files(pr, { 'pr.md' })
    end

    local w = waiting(run)
    if w then
        local marked = {}
        if w.kind == 'stage' and review then
            marked = #reviewing > 0 and reviewing or { review }
        elseif w.kind == 'approval' and by_gate[w.gate] then
            marked = { by_gate[w.gate] }
        else
            for _, path in ipairs(w.files) do
                local name = vim.fs.basename(path)
                -- The verdict is shown for the plan, for a stage and for the whole branch
                if name == 'review.verdict.md' and review then
                    vim.list_extend(marked, not planned and { plan } or #reviewing > 0 and reviewing or { review })
                elseif by_file[name] then
                    table.insert(marked, by_file[name])
                end
            end
        end
        -- A question, a block or an unknown file holds up the step being worked on
        if #marked == 0 then
            marked = {
                vim.iter(list):find(function(step)
                    return step.status ~= 'done'
                end) or list[#list],
            }
        end
        for _, step in ipairs(marked) do
            step.status = 'approval'
        end
    end
    return list
end

-- A window gets the bar if it shows a file and has no bar of its own. Without a focus, the bar shows the first
-- run and names it, followed by the number of the other runs
local function update_winbar()
    local all = state.runs
    local run = all[1]
    local expr = "%{%v:lua.require'custom.board'.winbar()%}"
    state.winbar = ''
    if run then
        -- Every step is a block in the color of its status that ends in an arrow into the next block. A step
        -- with the status of the one before it is shaded, so the two stay apart
        local colors = step_colors()
        local blocks, previous = {}, nil
        for _, step in ipairs(steps(run)) do
            local shaded = previous ~= nil and previous.status == step.status and not previous.shaded
            local bg = colors[step.status]
            previous = {
                status = step.status,
                shaded = shaded,
                bg = shaded and blend(bg, colors.text, 0.3) or bg,
                label = vim.fn.toupper(step.label):gsub('%%', '%%%%'),
            }
            table.insert(blocks, previous)
        end
        local parts = { '%<' }
        if #all > 1 then
            table.insert(parts, ('%%#WinBar# %s (+%d) '):format(run.slug:gsub('%%', '%%%%'), #all - 1))
        end
        for i, block in ipairs(blocks) do
            local next_bg = blocks[i + 1] and blocks[i + 1].bg or colors.bar
            table.insert(
                parts,
                ('%%#%s# %s %%#%s#%s'):format(
                    step_hl(colors.text, block.bg, true),
                    block.label,
                    step_hl(block.bg, next_bg),
                    '\u{e0b0}'
                )
            )
        end
        state.winbar = table.concat(parts) .. '%*'
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        local is_file = vim.api.nvim_win_get_config(win).relative == '' and vim.bo[buf].buftype == ''
        local current = vim.wo[win].winbar
        if run and is_file and current == '' then
            vim.wo[win][0].winbar = expr
        elseif current == expr and not (run and is_file) then
            vim.wo[win][0].winbar = ''
        end
    end
end

function M.winbar()
    return state.winbar
end

-- Bring the status line and the window bars up to date with the board
local function refresh_bars()
    update_winbar()
    -- Only once lualine is loaded, as requiring it would load it ahead of its VeryLazy event
    if package.loaded.lualine then
        pcall(require('lualine').refresh)
    end
end

------------------------------------------------------------------------------------------------------------------------
-- Loading
------------------------------------------------------------------------------------------------------------------------

local refresh, watch

local function report(msg)
    if msg ~= state.error then
        state.error = msg
        notify(msg, vim.log.levels.ERROR)
    end
end

-- Announce the stops that started waiting since the last dump, `quiet` takes them as they are
local function announce(quiet)
    local announced = {}
    for _, run in ipairs(state.all) do
        local w = run.waiting
        if w then
            announced[run.slug] = w.at
            local shown = not state.focus or run.slug == state.focus
            if not quiet and shown and state.announced[run.slug] ~= w.at then
                local msg = ({
                    question = '%s: Claude Code asks a question',
                    blocked = '%s: Claude Code is blocked',
                })[w.kind]
                if msg then
                    notify(msg:format(run.slug), vim.log.levels.WARN)
                else
                    notify(
                        ('%s of %s: approval needed, open with <leader>ba'):format(w.name, run.slug),
                        vim.log.levels.WARN
                    )
                end
            end
        end
    end
    state.announced = announced
end

-- Read the board with `ferrule board dump` in the directory nvim runs in, `quiet` without announcing the stops
-- already waiting. Changes during a dump read the board once more after it
function refresh(quiet)
    if not state.root then
        return
    end
    -- A deleted `.ferrule` takes its watcher along, so wait for it to be created again
    if vim.fn.isdirectory(state.root) == 0 then
        watch()
        return
    end
    if state.loading then
        state.pending = true
        return
    end
    state.loading = true
    local root = state.root
    local function done(res)
        state.loading = false
        if state.root ~= root then
            return
        end
        local doc
        if res.code ~= 0 then
            local lines = vim.split(vim.trim(res.stderr or ''), '\n')
            report('ferrule board dump failed: ' .. (lines[#lines] ~= '' and lines[#lines] or 'exit ' .. res.code))
        else
            local ok, decoded = pcall(vim.json.decode, res.stdout, { luanil = { object = true, array = true } })
            if ok and type(decoded) == 'table' and decoded.version == 1 then
                doc = decoded
            else
                report('ferrule board dump printed an unknown format')
            end
        end
        if doc then
            state.error = nil
            state.all = vim.tbl_map(to_run, doc.runs or {})
            table.sort(state.all, function(a, b)
                return a.slug < b.slug
            end)
            announce(quiet)
        else
            state.all = {}
        end
        apply_focus()
        refresh_bars()
        if state.pending then
            state.pending = false
            refresh()
        end
    end
    local ok, err = pcall(vim.system, { 'ferrule', 'board', 'dump' }, {
        text = true,
        cwd = vim.fs.dirname(root),
    }, vim.schedule_wrap(done))
    if not ok then
        state.loading = false
        report('Cannot run ferrule: ' .. tostring(err))
    end
end

local function unwatch()
    if state.watcher then
        state.watcher:stop()
        state.watcher:close()
        state.watcher = nil
    end
end

-- Watch a directory, calling `on_change` once its changes settled for the events `wanted(name, events)` accepts
local function start_watcher(dir, wanted, on_change)
    local watcher = assert(vim.uv.new_fs_event())
    local ok = watcher:start(dir, {}, function(err, name, events)
        if not err and wanted(name, events or {}) then
            state.timer:start(100, 0, vim.schedule_wrap(on_change))
        end
    end)
    if ok then
        state.watcher = watcher
    else
        watcher:close()
    end
end

-- A dump only creates and removes the database's `-wal` and `-shm` files, while ferrule writing to the board changes
-- the database or its `-wal`. Reacting to those changes only keeps a dump from causing the next one
local function board_changed(name, events)
    if name == 'state.db-shm' or name == 'state.db-wal' and not events.change then
        return false
    end
    return name ~= 'state.db' or events.change == true
end

-- Follow the board of the directory nvim runs in, if it has one, else wait for `.ferrule` to be created
function watch()
    unwatch()
    local cwd = vim.fn.getcwd(-1, -1)
    local root = cwd .. '/.ferrule'
    root = vim.fn.isdirectory(root) == 1 and root or nil
    -- The followed run and the opened stops belong to the board they were taken from
    if root ~= state.root then
        state.focus, state.seen, state.announced, state.error = nil, {}, {}, nil
    end
    state.root = root
    state.all, state.runs = {}, {}
    state.timer = state.timer or assert(vim.uv.new_timer())
    if not root then
        start_watcher(cwd, function(name)
            return name == '.ferrule'
        end, function()
            if vim.fn.isdirectory(cwd .. '/.ferrule') == 1 then
                watch()
            end
        end)
        refresh_bars()
        return
    end
    start_watcher(root, board_changed, refresh)
    refresh(true)
end

------------------------------------------------------------------------------------------------------------------------
-- Status line
------------------------------------------------------------------------------------------------------------------------

function M.has_cards()
    return #state.runs > 0
end

-- Every run with the stages being worked on and its progress, e.g. `󰨇 tab-bar-fill ▸ s3 inreview · 2/5`
function M.status()
    local parts = {}
    for _, run in ipairs(state.runs) do
        local active, done, total = {}, 0, 0
        for _, card in ipairs(run.stages) do
            if card.label:sub(1, 1) == 's' then
                total = total + 1
                done = done + (card.state == 'done' and 1 or 0)
            end
            if card.state == 'inprogress' or card.state == 'inreview' then
                table.insert(active, card.label .. ' ' .. card.state)
            end
        end
        local now = #active > 0 and table.concat(active, ', ') or run.parent.state or ''
        local progress = total > 0 and (' · %d/%d'):format(done, total) or ''
        table.insert(parts, ('%s ▸ %s%s'):format(run.slug, now, progress))
    end
    return #parts > 0 and '󰨇 ' .. table.concat(parts, ' │ ') or ''
end

------------------------------------------------------------------------------------------------------------------------
-- Approvals
------------------------------------------------------------------------------------------------------------------------

function M.has_approval()
    return #waits() > 0
end

-- What the first run waiting on the user waits for, e.g. `󰀦 Approve plan.summary.md (+1)`
function M.approval_status()
    local list = waits()
    if #list == 0 then
        return ''
    end
    local run = list[1]
    local w = waiting(run)
    local more = #list > 1 and (' (+%d)'):format(#list - 1) or ''
    if w.kind == 'question' then
        return '󰀦 Answer ' .. run.slug .. more
    elseif w.kind == 'blocked' then
        return '󰀦 Unblock ' .. run.slug .. more
    end
    return '󰀦 Approve ' .. w.name .. more
end

-- Open the files of the stop waiting on the user in a new tab, which takes it off the status line until the next stop
function M.open_approval()
    local function open(run)
        local w = run and waiting(run)
        if not w then
            return
        end
        -- Relative paths are relative to the directory of the board, not to the one of the current tab
        local base = vim.fs.dirname(state.root)
        local readable = {}
        for _, path in ipairs(w.files) do
            path = vim.fs.normalize(vim.fn.isabsolutepath(path) == 1 and path or vim.fs.joinpath(base, path))
            if vim.fn.filereadable(path) == 1 then
                table.insert(readable, path)
            end
        end
        -- The stop stays on the status line while there is nothing to open, so it is not lost
        if #readable == 0 then
            local msg = ({
                question = '%s: answer the question in Claude Code',
                blocked = '%s: Claude Code is blocked, see its terminal',
            })[w.kind] or ('%%s: %s does not exist'):format(w.name)
            notify(msg:format(run.slug), vim.log.levels.WARN)
            return
        end
        state.seen[run.slug] = w.at
        -- A tab of their own, the first file on top, keeps the files being worked on as they are
        vim.cmd.tabnew()
        -- A new tab takes over the directory of the current one, which may be a worktree under review. The files of
        -- the board belong to the directory nvim was started in, so the tab neither counts as one of the worktree
        -- nor shows its diff
        if vim.fn.haslocaldir(-1, 0) == 1 then
            vim.cmd.tcd(vim.fn.fnameescape(base))
            vim.t.worktree, vim.t.unified_base, vim.t.unified_tree = nil, nil, nil
        end
        for i, path in ipairs(readable) do
            vim.cmd((i == 1 and 'edit ' or 'belowright split ') .. vim.fn.fnameescape(path))
        end
        vim.cmd.wincmd('t')
        refresh_bars()
    end
    local list = waits()
    if #list == 0 then
        notify('Nothing waits for approval')
    elseif #list == 1 then
        open(list[1])
    else
        vim.ui.select(list, {
            prompt = 'Approval',
            format_item = function(run)
                local w = waiting(run)
                return ('%s  %s'):format(run.slug, w.kind == 'approval' and w.name or w.kind)
            end,
        }, open)
    end
end

------------------------------------------------------------------------------------------------------------------------
-- Focus
------------------------------------------------------------------------------------------------------------------------

-- Slugs of the runs on the board
local function slugs()
    return vim.tbl_map(function(run)
        return run.slug
    end, state.all)
end

function M.focused()
    return state.focus
end

-- Limit the status line, the window bar and the approvals of this session to one run, or show all runs with `nil`
function M.focus(slug)
    if not state.root then
        notify('No task board (.ferrule) in ' .. vim.fn.getcwd(-1, -1), vim.log.levels.WARN)
        return
    end
    if slug and not vim.list_contains(slugs(), slug) then
        notify(('No run %s on the board'):format(slug), vim.log.levels.ERROR)
        return
    end
    state.focus = slug
    apply_focus()
    refresh_bars()
    notify(slug and ('Following %s only'):format(slug) or 'Following all runs')
end

-- Pick the run to follow, each shown with the state of its parent card
function M.pick_focus()
    local all = 'All runs'
    local by_slug = {}
    for _, run in ipairs(state.all) do
        by_slug[run.slug] = run
    end
    vim.ui.select(vim.list_extend({ all }, slugs()), {
        prompt = 'Follow run',
        format_item = function(slug)
            local run = by_slug[slug]
            return (run and ('%s  %s'):format(slug, run.parent.state) or slug)
                .. (slug == state.focus and '  ●' or '')
        end,
    }, function(slug)
        if slug then
            M.focus(slug ~= all and slug or nil)
        end
    end)
end

------------------------------------------------------------------------------------------------------------------------
-- Commands and keymaps
------------------------------------------------------------------------------------------------------------------------

vim.api.nvim_create_user_command('Board', function(opts)
    if opts.fargs[1] == 'approval' then
        M.open_approval()
    elseif opts.fargs[1] == 'focus' then
        if opts.fargs[2] == 'all' then
            M.focus(nil)
        elseif opts.fargs[2] then
            M.focus(opts.fargs[2])
        else
            M.pick_focus()
        end
    else
        notify(('Unknown subcommand %s'):format(opts.fargs[1]), vim.log.levels.ERROR)
    end
end, {
    nargs = '+',
    desc = 'Open the file waiting for `approval`, or `focus [slug|all]` on one run',
    complete = function(lead, line)
        local candidates = line:match('^%s*%a+!?%s+focus%s') and vim.list_extend({ 'all' }, slugs())
            or { 'approval', 'focus' }
        return vim.tbl_filter(function(s)
            return s:sub(1, #lead) == lead
        end, candidates)
    end,
})

vim.keymap.set('n', '<leader>bf', M.pick_focus, { desc = 'Follow one run of the task board' })
vim.keymap.set('n', '<leader>ba', M.open_approval, { desc = 'Open file waiting for approval' })

vim.api.nvim_create_autocmd('DirChanged', { group = group, pattern = 'global', callback = watch })
vim.api.nvim_create_autocmd('VimLeavePre', { group = group, callback = unwatch })
vim.api.nvim_create_autocmd(
    { 'BufWinEnter', 'WinNew', 'TermOpen', 'ColorScheme' },
    { group = group, callback = vim.schedule_wrap(update_winbar) }
)
watch()

return M
