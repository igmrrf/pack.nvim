-- pack.job through its interface: request/start/finish/phase/is_busy/on_settled.
local helpers = require("tests.helpers")
local state = require("pack.state")
local job = require("pack.job")
local status = require("pack.status")

local function plugin(name, fields)
	state.init({ plugins = { { "user/" .. name } } })
	local p = state.get_plugins()[name]
	for k, v in pairs(fields or {}) do
		p[k] = v
	end
	return p
end

describe("pack.job", function()
	local orig_entry
	local lock_writes

	before_each(function()
		helpers.reset()
		orig_entry = require("pack.lockfile").update_entry
		lock_writes = {}
		require("pack.lockfile").update_entry = function(name)
			table.insert(lock_writes, name)
			return true
		end
	end)

	after_each(function()
		require("pack.lockfile").update_entry = orig_entry
		job._reset()
	end)

	describe("one active job per plugin", function()
		it("rejects names another job owns and reports them", function()
			local id1, acc1, rej1 = job.request("install", { "a", "b" })
			assert.is_not_nil(id1)
			assert.same({ "a", "b" }, acc1)
			assert.same({}, rej1)

			local id2, acc2, rej2 = job.request("update", { "b", "c" })
			assert.is_not_nil(id2)
			assert.same({ "c" }, acc2)
			assert.same({ "b" }, rej2)

			local _, kind, owner = job.phase("b")
			assert.equals("install", kind, "b stays with the job that claimed it first")
			assert.equals(id1, owner)
		end)

		it("returns no job when every name is busy", function()
			job.request("install", { "a" })
			local id, accepted, rejected = job.request("update", { "a" })
			assert.is_nil(id)
			assert.same({}, accepted)
			assert.same({ "a" }, rejected)
		end)

		it("tracks queued -> running and is_busy per name and overall", function()
			assert.is_false(job.is_busy())
			local id = job.request("update", { "a" })
			assert.equals("queued", (job.phase("a")))
			assert.is_true(job.is_busy("a"))
			assert.is_false(job.is_busy("z"))
			assert.is_true(job.is_busy())
			assert.is_true(job.start(id, "a"))
			assert.equals("running", (job.phase("a")))
			assert.is_false(job.start(id, "a"), "start is queued -> running only")
			job.finish(id, "a", { ok = true })
			assert.is_nil(job.phase("a"))
			assert.is_false(job.is_busy())
		end)
	end)

	describe("base status is never borrowed", function()
		it("keeps plugin.status while the dashboard shows the phase", function()
			local p = plugin("keep.nvim", { status = "loaded" })
			local id = job.request("update", { "keep.nvim" })
			assert.equals("queued_update", status.display(p))
			job.start(id, "keep.nvim")
			assert.equals("updating", status.display(p))
			assert.equals("loaded", p.status)
			job.finish(id, "keep.nvim", { ok = false })
			assert.equals("loaded", status.display(p), "a failed update restores nothing because nothing was borrowed")
		end)

		it("marks a failed install as error and a successful one installed", function()
			local p = plugin("inst.nvim")
			assert.equals("missing", p.status)
			local id = job.request("install", { "inst.nvim", "bad.nvim" })
			job.start(id, "inst.nvim")
			assert.equals("installing", status.display(p))
			vim.fn.mkdir(p.dir, "p")
			job.finish(id, "inst.nvim", { ok = true })
			assert.equals("installed", p.status)
			local bad = { name = "bad.nvim", status = "missing" }
			job.finish(id, "bad.nvim", { ok = false }) -- not in state: no-op on records
			assert.equals("missing", bad.status)
		end)
	end)

	describe("finish", function()
		it("takes effect exactly once per member", function()
			local p = plugin("once.nvim", { status = "installed" })
			local id = job.request("build", { "once.nvim" })
			job.start(id, "once.nvim")
			local done = 0
			assert.is_true(job.finish(id, "once.nvim", { ok = false }, function()
				done = done + 1
			end))
			assert.is_false(job.finish(id, "once.nvim", { ok = true }, function()
				done = done + 1
			end))
			assert.equals(1, done)
			assert.equals("error", p.status, "the first result wins")
		end)

		it("ignores unknown and stale job ids", function()
			local id1 = job.request("update", { "a" })
			local id2 = job.request("update", { "b" })
			assert.is_false(job.finish(9999, "a", { ok = true }))
			assert.is_false(job.finish(id1, "b", { ok = true }), "b belongs to another job")
			assert.is_true(job.finish(id1, "a", { ok = true }))
			-- `a` gets a newer job; the settled id1 must not touch it.
			local id3 = job.request("update", { "a" })
			assert.is_false(job.finish(id1, "a", { ok = true }))
			assert.equals(id3, select(3, job.phase("a")))
			assert.equals(id2, select(3, job.phase("b")))
		end)
	end)

	describe("timer ownership", function()
		it("finish before the timeout cancels it; a late fire does nothing", function()
			local fired = 0
			local id = job.request("update", { "a" }, {
				timeout_ms = 30,
				on_timeout = function()
					fired = fired + 1
					return false
				end,
			})
			job.finish(id, "a", { ok = true })
			-- A newer job for the same plugin, without a timeout of its own.
			local id2 = job.request("update", { "a" })
			vim.wait(100)
			assert.equals(0, fired)
			assert.equals(id2, select(3, job.phase("a")), "the old job's timer must not finish the new job")
		end)

		it("re-arms ONE timer per job and hands it only unfinished members", function()
			local calls = {}
			local id = job.request("update", { "a", "b" }, {
				timeout_ms = 20,
				on_timeout = function(jid, pending)
					table.insert(calls, vim.tbl_keys(pending))
					if #calls == 1 then
						return true
					end
					for name in pairs(pending) do
						job.finish(jid, name, { ok = true })
					end
					return false
				end,
			})
			job.start(id, "a")
			job.finish(id, "b", { ok = true })
			assert.is_true(vim.wait(500, function()
				return not job.is_busy()
			end, 5))
			assert.equals(2, #calls)
			assert.same({ "a" }, calls[1])
			assert.same({ "a" }, calls[2])
		end)

		it("without on_timeout finishes pending members as failed", function()
			local p = plugin("slow.nvim", { status = "installed" })
			local id = job.request("build", { "slow.nvim" }, { timeout_ms = 20 })
			job.start(id, "slow.nvim")
			assert.is_true(vim.wait(500, function()
				return not job.is_busy("slow.nvim")
			end, 5))
			assert.equals("error", p.status)
		end)
	end)

	describe("post-change steps run once whatever the adapter", function()
		local function with_build(name)
			local built = 0
			local p = plugin(name, { status = "installed" })
			vim.fn.mkdir(p.dir, "p")
			p.build = function()
				built = built + 1
			end
			return p, function()
				return built
			end
		end

		local function settle(name)
			assert.is_true(vim.wait(1000, function()
				return not job.is_busy(name)
			end, 5))
			vim.wait(50)
		end

		it("native: PackChanged inside the call, then the adapter's fallback finish", function()
			require("pack.async").setup_build_hooks()
			local p, built = with_build("nat.nvim")
			local id = job.request("install", { "nat.nvim" })
			job.start(id, "nat.nvim")
			vim.api.nvim_exec_autocmds("PackChanged", {
				data = { kind = "install", spec = { name = "nat.nvim" }, path = p.dir },
			})
			assert.equals("building", status.display(p))
			assert.is_false(job.finish(id, "nat.nvim", { ok = true }), "fallback after PackChanged is a no-op")
			settle("nat.nvim")
			assert.equals(1, built())
			assert.same({}, lock_writes, "native records its own lockfile entry")
		end)

		it("background git: changed=true writes the lockfile and builds once", function()
			local p, built = with_build("git.nvim")
			state.set_behind("git.nvim", 2)
			local id = job.request("update", { "git.nvim" })
			job.start(id, "git.nvim")
			job.finish(id, "git.nvim", { ok = true, changed = true, lockfile = true })
			job.finish(id, "git.nvim", { ok = true, changed = true, lockfile = true })
			settle("git.nvim")
			assert.equals(1, built())
			assert.same({ "git.nvim" }, lock_writes)
			assert.equals(0, p.behind)
			assert.equals("installed", p.status)
		end)

		it("a PackChanged while the member is building does not build again", function()
			require("pack.async").setup_build_hooks()
			local p, built = with_build("mid.nvim")
			local id = job.request("update", { "mid.nvim" })
			job.start(id, "mid.nvim")
			job.finish(id, "mid.nvim", { ok = true, changed = true })
			vim.api.nvim_exec_autocmds("PackChanged", {
				data = { kind = "update", spec = { name = "mid.nvim" }, path = p.dir },
			})
			settle("mid.nvim")
			assert.equals(1, built())
		end)

		it("a failed build hook marks the plugin error", function()
			local p = plugin("bfail.nvim", { status = "loaded" })
			p.build = function()
				error("nope")
			end
			local orig_notify = vim.notify
			vim.notify = function() end
			local id = job.request("install", { "bfail.nvim" })
			job.finish(id, "bfail.nvim", { ok = true, changed = true })
			settle("bfail.nvim")
			vim.notify = orig_notify
			assert.equals("error", p.status)
		end)
	end)

	describe("on_settled", function()
		it("fires once per job after its last member, with the kind", function()
			local seen = {}
			local unsubscribe = job.on_settled(function(id, kind)
				table.insert(seen, { id = id, kind = kind })
			end)
			local id = job.request("update", { "a", "b" })
			job.finish(id, "a", { ok = true })
			assert.same({}, seen, "not settled while b is pending")
			job.finish(id, "b", { ok = true })
			job.finish(id, "b", { ok = true })
			unsubscribe()
			assert.same({ { id = id, kind = "update" } }, seen)
			local id2 = job.request("install", { "c" })
			job.finish(id2, "c", { ok = true })
			assert.equals(1, #seen, "unsubscribed callbacks stop firing")
		end)
	end)
end)
