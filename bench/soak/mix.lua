-- mixed traffic: 45% lists, 25% one record, 10% search, 10% small hook, 5% JSON hook, 5% new records
local f = io.open(os.getenv("SOAK") .. "/env.txt"); local tok, id, cookie = f:read("*l"), f:read("*l"), f:read("*l"); f:close()
local g = { ["Cookie"] = cookie or "" }
local p = { ["Content-Type"] = "application/json", ["Authorization"] = tok, ["Cookie"] = cookie or "" }
local body = '{"title":"New post","author":"author1","body":"Lorem ipsum dolor sit amet","views":3,"public":true,"tags":["a","1"]}'
local R = "/api/collections/posts/records"
local bad = {}
-- MIX=read leaves out the new records, MIX=write sends nothing else.
local from, to = 1, 100
if os.getenv("MIX") == "read" then to = 95 elseif os.getenv("MIX") == "write" then from = 96 end
function init(a) math.randomseed(os.time()) end
function request()
  local n = math.random(from, to)
  if n <= 45 then return wrk.format("GET", R .. "?perPage=30&skipTotal=1&page=" .. math.random(20), g) end
  if n <= 70 then return wrk.format("GET", R .. "/" .. id, g) end
  if n <= 80 then return wrk.format("GET", R .. "?perPage=10&skipTotal=1&filter=(views%3E" .. math.random(2500) .. ")", g) end
  if n <= 90 then return wrk.format("GET", "/h/small", g) end
  if n <= 95 then return wrk.format("GET", "/h/json", g) end
  return wrk.format("POST", R, p, body)
end
function done(s, l, r)
  io.write(string.format("DONE requests=%d seconds=%.1f p50=%.1fms p90=%.1fms p99=%.1fms p99.9=%.1fms max=%.0fms non2xx=%d connect=%d read=%d write=%d timeout=%d\n",
    s.requests, s.duration/1e6, l:percentile(50)/1e3, l:percentile(90)/1e3, l:percentile(99)/1e3, l:percentile(99.9)/1e3, l.max/1e3, s.errors.status, s.errors.connect, s.errors.read, s.errors.write, s.errors.timeout))
end
