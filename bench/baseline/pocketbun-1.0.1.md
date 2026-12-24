# PocketBun Upstream-Port Benchmark Result

- machine: m2-max
- timestamp: 2026-12-23T20:45:37.849Z
- tests: create,auth,search,custom,delete
- benchmark source: 76f31672094d015f272fbbcf6b5fe3551299f92b
- server mode: jit
- server workers: 3
- load generator: http://127.0.0.1:19100
- benchmark target host: 127.0.0.1
- warmup request target/cap: 1000
## Creating organizations (100)
#### Creating 50 organizations [reqs:50, conc:10, rule:`""`]
```
┌─ Best:      1.45533ms
├─ Worst:     43.828293ms
├─ Completed: 79.678012ms
├─ Workers:   0=25 1=25
└─ Errors:    0
```
#### Creating 50 organizations [reqs:50, conc:10, rule:`"@request.body.name != ''"`]
```
┌─ Best:      1.066887ms
├─ Worst:     9.276139ms
├─ Completed: 21.97302ms
├─ Workers:   0=6 1=44
└─ Errors:    0
```

## Creating permissions (50)
#### Creating 25 permissions [reqs:25, conc:5, rule:`""`]
```
┌─ Best:      1.874641ms
├─ Worst:     21.422055ms
├─ Completed: 61.071732ms
├─ Workers:   1=25
└─ Errors:    0
```
#### Creating 25 permissions [reqs:25, conc:5, rule:`"@request.body.name != ''"`]
```
┌─ Best:      1.277429ms
├─ Worst:     5.516416ms
├─ Completed: 18.21993ms
├─ Workers:   1=24 2=1
└─ Errors:    0
```

## Creating users (500 - expected to be slow due to passwordHash generation)
#### Creating 250 users [reqs:250, conc:50, rule:`""`]
```
┌─ Best:      119.362266ms
├─ Worst:     5.572209099s
├─ Completed: 7.926091101s
├─ Workers:   0=56 1=132 2=62
└─ Errors:    0
```
#### Creating 250 users [reqs:250, conc:50, rule:`"@request.body.email != '' && @request.body.permissions:length > 0"`]
```
┌─ Best:      163.261329ms
├─ Worst:     4.277423249s
├─ Completed: 8.015853423s
├─ Workers:   0=93 1=55 2=102
└─ Errors:    0
```

## Creating posts (10k, 25k, 50k, 100k)
#### Creating 5000 posts10k [reqs:5000, conc:500, rule:`""`]
```
┌─ Best:      694.604µs
├─ Worst:     1.915981895s
├─ Completed: 2.529934416s
├─ Workers:   0=1666 1=2028 2=1306
└─ Errors:    0
```
#### Creating 5000 posts10k [reqs:5000, conc:500, rule:`"@request.auth.id != '' && @request.body.public:isset = true"`]
```
┌─ Best:      8.952987ms
├─ Worst:     1.556076s
├─ Completed: 3.788261749s
├─ Workers:   0=1693 1=1540 2=1767
└─ Errors:    0
```
#### Creating 12500 posts25k [reqs:12500, conc:500, rule:`""`]
```
┌─ Best:      890.098µs
├─ Worst:     2.121367795s
├─ Completed: 8.115902896s
├─ Workers:   0=3723 1=4595 2=4182
└─ Errors:    0
```
#### Creating 12500 posts25k [reqs:12500, conc:500, rule:`"@request.auth.id != '' && @request.body.public:isset = true"`]
```
┌─ Best:      1.841ms
├─ Worst:     1.834972659s
├─ Completed: 8.158742451s
├─ Workers:   0=3840 1=3965 2=4695
└─ Errors:    0
```
#### Creating 25000 posts50k [reqs:25000, conc:500, rule:`""`]
```
┌─ Best:      855.042µs
├─ Worst:     2.194960733s
├─ Completed: 11.330361224s
├─ Workers:   0=7782 1=8374 2=8844
└─ Errors:    0
```
#### Creating 25000 posts50k [reqs:25000, conc:500, rule:`"@request.auth.id != '' && @request.body.public:isset = true"`]
```
┌─ Best:      1.114096ms
├─ Worst:     2.116647514s
├─ Completed: 14.630071182s
├─ Workers:   0=8136 1=8443 2=8421
└─ Errors:    0
```
#### Creating 50000 posts100k [reqs:50000, conc:500, rule:`""`]
```
┌─ Best:      930.894µs
├─ Worst:     1.54775014s
├─ Completed: 19.289964394s
├─ Workers:   0=16083 1=16745 2=17172
└─ Errors:    0
```
#### Creating 50000 posts100k [reqs:50000, conc:500, rule:`"@request.auth.id != '' && @request.body.public:isset = true"`]
```
┌─ Best:      1.945795ms
├─ Worst:     2.31468807s
├─ Completed: 29.777190174s
├─ Workers:   0=17538 1=16121 2=16341
└─ Errors:    0
```

## User auth with password (expected to be slow due to passwordHash verification)
#### users auth with email/pass - high concurrency [reqs:250, conc:250]
```
┌─ Best:      267.681496ms
├─ Worst:     7.439630693s
├─ Completed: 7.441722882s
├─ Workers:   0=66 1=93 2=91
└─ Errors:    0
```
#### users auth with email/pass - small concurrency [reqs:250, conc:10]
```
┌─ Best:      82.283831ms
├─ Worst:     700.280757ms
├─ Completed: 7.300542277s
├─ Workers:   0=80 1=91 2=79
└─ Errors:    0
```

## User auth refresh
#### users - auth refresh (high concurrency) [reqs:1000, conc:1000]
```
┌─ Best:      62.070226ms
├─ Worst:     152.094656ms
├─ Completed: 154.744242ms
├─ Workers:   0=363 1=303 2=334
└─ Errors:    0
```
#### users - auth refresh (medium concurrency) [reqs:1000, conc:100]
```
┌─ Best:      5.882328ms
├─ Worst:     74.900438ms
├─ Completed: 260.722253ms
├─ Workers:   0=398 1=310 2=292
└─ Errors:    0
```

## List records
#### users - getOne for auth refresh comparison (medium concurrency) [reqs:1000, conc:100, rule:`""`, query:`/kphzqylgja8obok`]
```
┌─ Best:      3.056223ms
├─ Worst:     28.784691ms
├─ Completed: 142.204324ms
├─ Workers:   0=299 1=349 2=352
└─ Errors:    0
```
#### users - getOne for auth refresh comparison (high concurrency) [reqs:1000, conc:1000, rule:`""`, query:`/kphzqylgja8obok`]
```
┌─ Best:      45.548289ms
├─ Worst:     99.065903ms
├─ Completed: 101.343496ms
├─ Workers:   0=316 1=332 2=352
└─ Errors:    0
```
#### posts10k - simpleA (many requests, no rules, no concurrency) [reqs:1000, conc:1, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      576.062µs
├─ Worst:     15.335778ms
├─ Completed: 2.324052245s
├─ Workers:   0=323 1=328 2=349
└─ Errors:    0
```
#### posts10k - simpleB (many requests, no rules, high concurrency) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      69.436751ms
├─ Worst:     481.842736ms
├─ Completed: 491.434464ms
├─ Workers:   0=350 1=320 2=330
└─ Errors:    0
```
#### posts10k - simpleC (many requests, no rules, high concurrency, skipTotal) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      56.258069ms
├─ Worst:     223.8731ms
├─ Completed: 226.880442ms
├─ Workers:   0=188 1=415 2=397
└─ Errors:    0
```
#### posts10k - mixed read and write (simpleA list with additional 300 concurrent random posts10k updates running in the background) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      49.866543ms
├─ Worst:     266.067161ms
├─ Completed: 268.453406ms
├─ Workers:   0=188 1=415 2=397
└─ Errors:    0
```
#### posts10k - expand author [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author`]
```
┌─ Best:      1.613595ms
├─ Worst:     26.96945ms
├─ Completed: 117.864773ms
├─ Workers:   0=68 1=7 2=25
└─ Errors:    0
```
#### posts10k - expand author (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author&fields=id,collectionId,expand.author.id`]
```
┌─ Best:      2.046833ms
├─ Worst:     18.785735ms
├─ Completed: 96.874293ms
├─ Workers:   0=52 1=26 2=22
└─ Errors:    0
```
#### posts10k - expand author.permissions [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions`]
```
┌─ Best:      1.752013ms
├─ Worst:     26.278283ms
├─ Completed: 106.561699ms
├─ Workers:   0=34 1=31 2=35
└─ Errors:    0
```
#### posts10k - expand author.permissions (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions&fields=id,collectionId,expand.author.id,expand.author.expand.permissions.id`]
```
┌─ Best:      2.762736ms
├─ Worst:     44.133985ms
├─ Completed: 196.904084ms
├─ Workers:   0=39 1=31 2=30
└─ Errors:    0
```
#### posts10k - simple auth rule [reqs:100, conc:10, rule:`"@request.auth.id != ''"`, query:`?perPage=20`]
```
┌─ Best:      2.163991ms
├─ Worst:     96.772001ms
├─ Completed: 186.885158ms
├─ Workers:   0=55 1=22 2=23
└─ Errors:    0
```
#### posts10k - author check (no index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      6.697466ms
├─ Worst:     76.732892ms
├─ Completed: 327.556397ms
├─ Workers:   0=23 1=42 2=35
└─ Errors:    0
```
#### posts10k - author check (with index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      948.136µs
├─ Worst:     46.668428ms
├─ Completed: 134.962976ms
├─ Workers:   0=31 1=33 2=36
└─ Errors:    0
```
#### posts10k - author check (with index and skipTotal) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      712.186µs
├─ Worst:     18.512616ms
├─ Completed: 40.190409ms
├─ Workers:   0=35 1=33 2=32
└─ Errors:    0
```
#### posts10k - author.id (extra join) check (no index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      6.861402ms
├─ Worst:     54.654364ms
├─ Completed: 261.898087ms
├─ Workers:   0=34 1=34 2=32
└─ Errors:    0
```
#### posts10k - author.id (extra join) check (with index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      1.250359ms
├─ Worst:     81.813867ms
├─ Completed: 183.755898ms
├─ Workers:   0=31 1=34 2=35
└─ Errors:    0
```
#### posts10k - author.id (extra join) check (with index and skipTotal) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      827.502µs
├─ Worst:     24.812592ms
├─ Completed: 71.99125ms
├─ Workers:   0=36 1=33 2=31
└─ Errors:    0
```
#### posts10k - loose large text search (no index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      7.235458ms
├─ Worst:     88.953087ms
├─ Completed: 384.22305ms
├─ Workers:   0=5 1=43 2=52
└─ Errors:    0
```
#### posts10k - loose large text search (with index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      4.850787ms
├─ Worst:     71.067358ms
├─ Completed: 362.11696ms
├─ Workers:   1=53 2=47
└─ Errors:    0
```
#### posts10k - loose large text search (with index and skipTotal) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.419895ms
├─ Worst:     31.893002ms
├─ Completed: 97.277664ms
├─ Workers:   0=68 1=7 2=25
└─ Errors:    0
```
#### posts10k - multiple select :each (no index, match-all) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20`]
```
┌─ Best:      31.094454ms
├─ Worst:     362.99691ms
├─ Completed: 1.846389199s
├─ Workers:   0=52 1=26 2=22
└─ Errors:    0
```
#### posts10k - multiple select :each (no index, match-all, skipTotal) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      970.878µs
├─ Worst:     27.145709ms
├─ Completed: 88.070753ms
├─ Workers:   0=34 1=31 2=35
└─ Errors:    0
```
#### posts10k - multiple select :each (no index, at-least-one) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20`]
```
┌─ Best:      13.131032ms
├─ Worst:     132.317888ms
├─ Completed: 652.71877ms
├─ Workers:   0=39 1=31 2=30
└─ Errors:    0
```
#### posts10k - multiple select :each (no index, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.254498ms
├─ Worst:     15.466231ms
├─ Completed: 56.469334ms
├─ Workers:   0=55 1=22 2=23
└─ Errors:    0
```
#### posts10k - nested single relations lookup (no indexes) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20`]
```
┌─ Best:      19.991882ms
├─ Worst:     151.022603ms
├─ Completed: 814.124386ms
├─ Workers:   0=23 1=42 2=35
└─ Errors:    0
```
#### posts10k - nested single relations lookup (no indexes, skipTotal) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      916.076µs
├─ Worst:     9.500107ms
├─ Completed: 45.505311ms
├─ Workers:   0=31 1=33 2=36
└─ Errors:    0
```
#### posts10k - nested multiple relations lookup (no indexes, match-all) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20`]
```
┌─ Best:      15.306144ms
├─ Worst:     140.367765ms
├─ Completed: 609.283007ms
├─ Workers:   0=35 1=33 2=32
└─ Errors:    0
```
#### posts10k - nested multiple relations lookup (no indexes, match-all, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      3.114592ms
├─ Worst:     39.238084ms
├─ Completed: 149.189328ms
├─ Workers:   0=34 1=34 2=32
└─ Errors:    0
```
#### posts10k - nested multiple relations lookup (no indexes, at-least-one) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20`]
```
┌─ Best:      19.627473ms
├─ Worst:     149.982686ms
├─ Completed: 713.696975ms
├─ Workers:   0=31 1=34 2=35
└─ Errors:    0
```
#### posts10k - nested multiple relations lookup (no indexes, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.831462ms
├─ Worst:     22.015291ms
├─ Completed: 86.887159ms
├─ Workers:   0=36 1=33 2=31
└─ Errors:    0
```
#### posts25k - simpleA (many requests, no rules, no concurrency) [reqs:1000, conc:1, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      563.129µs
├─ Worst:     41.767587ms
├─ Completed: 2.625592549s
├─ Workers:   0=342 1=321 2=337
└─ Errors:    0
```
#### posts25k - simpleB (many requests, no rules, high concurrency) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      62.217102ms
├─ Worst:     274.510935ms
├─ Completed: 282.110783ms
├─ Workers:   0=354 1=314 2=332
└─ Errors:    0
```
#### posts25k - simpleC (many requests, no rules, high concurrency, skipTotal) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      50.570105ms
├─ Worst:     197.771772ms
├─ Completed: 200.150825ms
├─ Workers:   0=310 1=376 2=314
└─ Errors:    0
```
#### posts25k - mixed read and write (simpleA list with additional 300 concurrent random posts25k updates running in the background) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      83.957592ms
├─ Worst:     317.220459ms
├─ Completed: 319.804623ms
├─ Workers:   0=310 1=376 2=314
└─ Errors:    0
```
#### posts25k - expand author [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author`]
```
┌─ Best:      1.713653ms
├─ Worst:     95.500403ms
├─ Completed: 183.058572ms
├─ Workers:   0=63 1=12 2=25
└─ Errors:    0
```
#### posts25k - expand author (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author&fields=id,collectionId,expand.author.id`]
```
┌─ Best:      2.018732ms
├─ Worst:     26.681995ms
├─ Completed: 104.470194ms
├─ Workers:   0=40 1=24 2=36
└─ Errors:    0
```
#### posts25k - expand author.permissions [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions`]
```
┌─ Best:      2.377098ms
├─ Worst:     45.904353ms
├─ Completed: 157.454196ms
├─ Workers:   0=40 1=31 2=29
└─ Errors:    0
```
#### posts25k - expand author.permissions (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions&fields=id,collectionId,expand.author.id,expand.author.expand.permissions.id`]
```
┌─ Best:      3.857135ms
├─ Worst:     47.501047ms
├─ Completed: 257.010084ms
├─ Workers:   0=21 1=39 2=40
└─ Errors:    0
```
#### posts25k - simple auth rule [reqs:100, conc:10, rule:`"@request.auth.id != ''"`, query:`?perPage=20`]
```
┌─ Best:      1.287379ms
├─ Worst:     46.730813ms
├─ Completed: 101.812733ms
├─ Workers:   0=32 1=42 2=26
└─ Errors:    0
```
#### posts25k - author check (no index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      10.856023ms
├─ Worst:     111.803265ms
├─ Completed: 548.912319ms
├─ Workers:   0=30 1=41 2=29
└─ Errors:    0
```
#### posts25k - author check (with index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      967.863µs
├─ Worst:     13.694681ms
├─ Completed: 58.460404ms
├─ Workers:   0=28 1=42 2=30
└─ Errors:    0
```
#### posts25k - author check (with index and skipTotal) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      765.927µs
├─ Worst:     36.221506ms
├─ Completed: 66.957414ms
├─ Workers:   0=43 1=31 2=26
└─ Errors:    0
```
#### posts25k - author.id (extra join) check (no index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      13.544281ms
├─ Worst:     103.339638ms
├─ Completed: 580.812205ms
├─ Workers:   0=29 1=30 2=41
└─ Errors:    0
```
#### posts25k - author.id (extra join) check (with index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      890.709µs
├─ Worst:     14.233655ms
├─ Completed: 51.888542ms
├─ Workers:   0=24 1=48 2=28
└─ Errors:    0
```
#### posts25k - author.id (extra join) check (with index and skipTotal) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.1218ms
├─ Worst:     10.390406ms
├─ Completed: 43.29923ms
├─ Workers:   0=10 1=51 2=39
└─ Errors:    0
```
#### posts25k - loose large text search (no index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      13.824263ms
├─ Worst:     167.111726ms
├─ Completed: 1.213769764s
├─ Workers:   0=14 1=31 2=55
└─ Errors:    0
```
#### posts25k - loose large text search (with index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      15.972935ms
├─ Worst:     140.891182ms
├─ Completed: 935.337201ms
├─ Workers:   0=69 2=31
└─ Errors:    0
```
#### posts25k - loose large text search (with index and skipTotal) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.005864ms
├─ Worst:     23.665415ms
├─ Completed: 60.730333ms
├─ Workers:   0=63 1=12 2=25
└─ Errors:    0
```
#### posts25k - multiple select :each (no index, match-all) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20`]
```
┌─ Best:      88.155071ms
├─ Worst:     823.726707ms
├─ Completed: 3.986818358s
├─ Workers:   0=40 1=24 2=36
└─ Errors:    0
```
#### posts25k - multiple select :each (no index, match-all, skipTotal) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.101672ms
├─ Worst:     65.916554ms
├─ Completed: 122.742132ms
├─ Workers:   0=40 1=31 2=29
└─ Errors:    0
```
#### posts25k - multiple select :each (no index, at-least-one) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20`]
```
┌─ Best:      32.199253ms
├─ Worst:     377.012326ms
├─ Completed: 1.803544382s
├─ Workers:   0=21 1=39 2=40
└─ Errors:    0
```
#### posts25k - multiple select :each (no index, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      872.024µs
├─ Worst:     33.735334ms
├─ Completed: 107.547877ms
├─ Workers:   0=32 1=42 2=26
└─ Errors:    0
```
#### posts25k - nested single relations lookup (no indexes) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20`]
```
┌─ Best:      67.751823ms
├─ Worst:     456.615118ms
├─ Completed: 1.924941605s
├─ Workers:   0=30 1=41 2=29
└─ Errors:    0
```
#### posts25k - nested single relations lookup (no indexes, skipTotal) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.187924ms
├─ Worst:     12.760541ms
├─ Completed: 49.908674ms
├─ Workers:   0=28 1=42 2=30
└─ Errors:    0
```
#### posts25k - nested multiple relations lookup (no indexes, match-all) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20`]
```
┌─ Best:      28.721444ms
├─ Worst:     312.338768ms
├─ Completed: 1.485926267s
├─ Workers:   0=43 1=31 2=26
└─ Errors:    0
```
#### posts25k - nested multiple relations lookup (no indexes, match-all, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      2.436919ms
├─ Worst:     76.930312ms
├─ Completed: 173.037017ms
├─ Workers:   0=29 1=30 2=41
└─ Errors:    0
```
#### posts25k - nested multiple relations lookup (no indexes, at-least-one) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20`]
```
┌─ Best:      35.634051ms
├─ Worst:     420.278237ms
├─ Completed: 2.020668428s
├─ Workers:   0=24 1=48 2=28
└─ Errors:    0
```
#### posts25k - nested multiple relations lookup (no indexes, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      2.142752ms
├─ Worst:     17.80595ms
├─ Completed: 89.358824ms
├─ Workers:   0=10 1=51 2=39
└─ Errors:    0
```
#### posts50k - simpleA (many requests, no rules, no concurrency) [reqs:1000, conc:1, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      625.265µs
├─ Worst:     44.516448ms
├─ Completed: 2.813348117s
├─ Workers:   0=380 1=293 2=327
└─ Errors:    0
```
#### posts50k - simpleB (many requests, no rules, high concurrency) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      54.280106ms
├─ Worst:     261.624635ms
├─ Completed: 266.079081ms
├─ Workers:   0=342 1=308 2=350
└─ Errors:    0
```
#### posts50k - simpleC (many requests, no rules, high concurrency, skipTotal) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      245.536265ms
├─ Worst:     398.69483ms
├─ Completed: 412.864977ms
├─ Workers:   0=290 1=368 2=342
└─ Errors:    0
```
#### posts50k - mixed read and write (simpleA list with additional 300 concurrent random posts50k updates running in the background) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      89.530803ms
├─ Worst:     289.302795ms
├─ Completed: 292.23068ms
├─ Workers:   0=290 1=368 2=342
└─ Errors:    0
```
#### posts50k - expand author [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author`]
```
┌─ Best:      1.32561ms
├─ Worst:     22.748828ms
├─ Completed: 76.293896ms
├─ Workers:   0=21 1=25 2=54
└─ Errors:    0
```
#### posts50k - expand author (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author&fields=id,collectionId,expand.author.id`]
```
┌─ Best:      2.040841ms
├─ Worst:     40.129206ms
├─ Completed: 112.418622ms
├─ Workers:   0=36 1=35 2=29
└─ Errors:    0
```
#### posts50k - expand author.permissions [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions`]
```
┌─ Best:      2.339108ms
├─ Worst:     39.217468ms
├─ Completed: 141.165664ms
├─ Workers:   0=52 1=19 2=29
└─ Errors:    0
```
#### posts50k - expand author.permissions (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions&fields=id,collectionId,expand.author.id,expand.author.expand.permissions.id`]
```
┌─ Best:      2.872431ms
├─ Worst:     80.412938ms
├─ Completed: 245.276089ms
├─ Workers:   0=53 1=21 2=26
└─ Errors:    0
```
#### posts50k - simple auth rule [reqs:100, conc:10, rule:`"@request.auth.id != ''"`, query:`?perPage=20`]
```
┌─ Best:      2.666667ms
├─ Worst:     27.454113ms
├─ Completed: 130.12654ms
├─ Workers:   0=37 1=36 2=27
└─ Errors:    0
```
#### posts50k - author check (no index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      31.123049ms
├─ Worst:     389.866256ms
├─ Completed: 1.498363188s
├─ Workers:   0=29 1=37 2=34
└─ Errors:    0
```
#### posts50k - author check (with index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      1.231344ms
├─ Worst:     93.594135ms
├─ Completed: 158.902457ms
├─ Workers:   0=28 1=36 2=36
└─ Errors:    0
```
#### posts50k - author check (with index and skipTotal) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      895.207µs
├─ Worst:     14.370121ms
├─ Completed: 52.927878ms
├─ Workers:   0=34 1=35 2=31
└─ Errors:    0
```
#### posts50k - author.id (extra join) check (no index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      32.3478ms
├─ Worst:     586.520271ms
├─ Completed: 1.621662793s
├─ Workers:   0=29 1=36 2=35
└─ Errors:    0
```
#### posts50k - author.id (extra join) check (with index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      1.029358ms
├─ Worst:     105.260469ms
├─ Completed: 182.656018ms
├─ Workers:   0=10 1=48 2=42
└─ Errors:    0
```
#### posts50k - author.id (extra join) check (with index and skipTotal) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      710.563µs
├─ Worst:     21.400166ms
├─ Completed: 80.754086ms
├─ Workers:   0=11 1=44 2=45
└─ Errors:    0
```
#### posts50k - loose large text search (no index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      36.189026ms
├─ Worst:     301.677822ms
├─ Completed: 1.469055936s
├─ Workers:   0=33 1=33 2=34
└─ Errors:    0
```
#### posts50k - loose large text search (with index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      21.905146ms
├─ Worst:     272.153962ms
├─ Completed: 1.617140023s
├─ Workers:   0=70 1=17 2=13
└─ Errors:    0
```
#### posts50k - loose large text search (with index and skipTotal) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.058943ms
├─ Worst:     37.274659ms
├─ Completed: 90.10138ms
├─ Workers:   0=21 1=25 2=54
└─ Errors:    0
```
#### posts50k - multiple select :each (no index, match-all) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20`]
```
┌─ Best:      202.802119ms
├─ Worst:     1.839124631s
├─ Completed: 8.834264364s
├─ Workers:   0=36 1=35 2=29
└─ Errors:    0
```
#### posts50k - multiple select :each (no index, match-all, skipTotal) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      2.193035ms
├─ Worst:     89.993257ms
├─ Completed: 219.544758ms
├─ Workers:   0=52 1=19 2=29
└─ Errors:    0
```
#### posts50k - multiple select :each (no index, at-least-one) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20`]
```
┌─ Best:      68.841585ms
├─ Worst:     890.955084ms
├─ Completed: 4.872610897s
├─ Workers:   0=53 1=21 2=26
└─ Errors:    0
```
#### posts50k - multiple select :each (no index, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.083088ms
├─ Worst:     14.110406ms
├─ Completed: 44.171577ms
├─ Workers:   0=37 1=36 2=27
└─ Errors:    0
```
#### posts50k - nested single relations lookup (no indexes) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20`]
```
┌─ Best:      97.163413ms
├─ Worst:     717.633043ms
├─ Completed: 4.040826567s
├─ Workers:   0=29 1=37 2=34
└─ Errors:    0
```
#### posts50k - nested single relations lookup (no indexes, skipTotal) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.909469ms
├─ Worst:     23.873954ms
├─ Completed: 79.000086ms
├─ Workers:   0=28 1=36 2=36
└─ Errors:    0
```
#### posts50k - nested multiple relations lookup (no indexes, match-all) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20`]
```
┌─ Best:      95.914665ms
├─ Worst:     864.098841ms
├─ Completed: 3.747226658s
├─ Workers:   0=34 1=35 2=31
└─ Errors:    0
```
#### posts50k - nested multiple relations lookup (no indexes, match-all, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      3.879751ms
├─ Worst:     37.832661ms
├─ Completed: 160.657775ms
├─ Workers:   0=29 1=36 2=35
└─ Errors:    0
```
#### posts50k - nested multiple relations lookup (no indexes, at-least-one) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20`]
```
┌─ Best:      119.029453ms
├─ Worst:     1.004275304s
├─ Completed: 5.417996963s
├─ Workers:   0=10 1=48 2=42
└─ Errors:    0
```
#### posts50k - nested multiple relations lookup (no indexes, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.525028ms
├─ Worst:     54.456324ms
├─ Completed: 146.99981ms
├─ Workers:   0=11 1=44 2=45
└─ Errors:    0
```
#### posts100k - simpleA (many requests, no rules, no concurrency) [reqs:1000, conc:1, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      566.69µs
├─ Worst:     43.964981ms
├─ Completed: 3.156692651s
├─ Workers:   0=393 1=294 2=313
└─ Errors:    0
```
#### posts100k - simpleB (many requests, no rules, high concurrency) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      74.785123ms
├─ Worst:     404.437409ms
├─ Completed: 408.235501ms
├─ Workers:   0=352 1=314 2=334
└─ Errors:    0
```
#### posts100k - simpleC (many requests, no rules, high concurrency, skipTotal) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      52.485801ms
├─ Worst:     240.768885ms
├─ Completed: 243.617746ms
├─ Workers:   0=308 1=363 2=329
└─ Errors:    0
```
#### posts100k - mixed read and write (simpleA list with additional 300 concurrent random posts100k updates running in the background) [reqs:1000, conc:1000, rule:`""`, query:`?perPage=20`]
```
┌─ Best:      338.579585ms
├─ Worst:     909.814873ms
├─ Completed: 916.044502ms
├─ Workers:   0=308 1=363 2=329
└─ Errors:    0
```
#### posts100k - expand author [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author`]
```
┌─ Best:      1.577806ms
├─ Worst:     25.341524ms
├─ Completed: 79.618562ms
├─ Workers:   0=46 1=46 2=8
└─ Errors:    0
```
#### posts100k - expand author (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author&fields=id,collectionId,expand.author.id`]
```
┌─ Best:      2.34603ms
├─ Worst:     112.510212ms
├─ Completed: 304.686849ms
├─ Workers:   0=6 1=19 2=75
└─ Errors:    0
```
#### posts100k - expand author.permissions [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions`]
```
┌─ Best:      2.893296ms
├─ Worst:     297.242324ms
├─ Completed: 586.690305ms
├─ Workers:   1=40 2=60
└─ Errors:    0
```
#### posts100k - expand author.permissions (limited fields) [reqs:100, conc:10, rule:`""`, query:`?perPage=20&expand=author.permissions&fields=id,collectionId,expand.author.id,expand.author.expand.permissions.id`]
```
┌─ Best:      4.835697ms
├─ Worst:     62.588804ms
├─ Completed: 275.083189ms
├─ Workers:   0=27 1=52 2=21
└─ Errors:    0
```
#### posts100k - simple auth rule [reqs:100, conc:10, rule:`"@request.auth.id != ''"`, query:`?perPage=20`]
```
┌─ Best:      3.171521ms
├─ Worst:     52.596597ms
├─ Completed: 282.77515ms
├─ Workers:   0=68 1=6 2=26
└─ Errors:    0
```
#### posts100k - author check (no index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      56.953301ms
├─ Worst:     862.957802ms
├─ Completed: 4.928841652s
├─ Workers:   0=16 1=16 2=68
└─ Errors:    0
```
#### posts100k - author check (with index) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      1.165902ms
├─ Worst:     86.457807ms
├─ Completed: 147.95045ms
├─ Workers:   0=55 1=9 2=36
└─ Errors:    0
```
#### posts100k - author check (with index and skipTotal) [reqs:100, conc:10, rule:`"author = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      2.092369ms
├─ Worst:     54.367672ms
├─ Completed: 163.940718ms
├─ Workers:   0=63 1=1 2=36
└─ Errors:    0
```
#### posts100k - author.id (extra join) check (no index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      60.231922ms
├─ Worst:     1.367194431s
├─ Completed: 4.94575222s
├─ Workers:   0=41 1=32 2=27
└─ Errors:    0
```
#### posts100k - author.id (extra join) check (with index) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20`]
```
┌─ Best:      642.492µs
├─ Worst:     20.859426ms
├─ Completed: 65.347242ms
├─ Workers:   0=43 1=23 2=34
└─ Errors:    0
```
#### posts100k - author.id (extra join) check (with index and skipTotal) [reqs:100, conc:10, rule:`"author.id = @request.auth.id"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      713.944µs
├─ Worst:     183.155384ms
├─ Completed: 313.128666ms
├─ Workers:   0=17 1=39 2=44
└─ Errors:    0
```
#### posts100k - loose large text search (no index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      96.115816ms
├─ Worst:     846.441105ms
├─ Completed: 4.506589466s
├─ Workers:   0=52 1=48
└─ Errors:    0
```
#### posts100k - loose large text search (with index) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20`]
```
┌─ Best:      96.465612ms
├─ Worst:     733.80269ms
├─ Completed: 5.692070432s
├─ Workers:   0=9 1=91
└─ Errors:    0
```
#### posts100k - loose large text search (with index and skipTotal) [reqs:100, conc:10, rule:`"description ~ 'ipsum dolor'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.592304ms
├─ Worst:     34.244658ms
├─ Completed: 144.783034ms
├─ Workers:   0=46 1=46 2=8
└─ Errors:    0
```
#### posts100k - multiple select :each (no index, match-all) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20`]
```
┌─ Best:      423.789222ms
├─ Worst:     5.586794735s
├─ Completed: 39.416466108s
├─ Workers:   0=6 1=19 2=75
└─ Errors:    0
```
#### posts100k - multiple select :each (no index, match-all, skipTotal) [reqs:100, conc:10, rule:`"type:each != 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.532884ms
├─ Worst:     24.15563ms
├─ Completed: 109.038288ms
├─ Workers:   1=40 2=60
└─ Errors:    0
```
#### posts100k - multiple select :each (no index, at-least-one) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20`]
```
┌─ Best:      176.856261ms
├─ Worst:     1.925194908s
├─ Completed: 11.910061324s
├─ Workers:   0=27 1=52 2=21
└─ Errors:    0
```
#### posts100k - multiple select :each (no index, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"type:each ?!= 'c'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.074934ms
├─ Worst:     11.393502ms
├─ Completed: 55.407889ms
├─ Workers:   0=68 1=6 2=26
└─ Errors:    0
```
#### posts100k - nested single relations lookup (no indexes) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20`]
```
┌─ Best:      195.305576ms
├─ Worst:     2.635697314s
├─ Completed: 16.895346409s
├─ Workers:   0=16 1=16 2=68
└─ Errors:    0
```
#### posts100k - nested single relations lookup (no indexes, skipTotal) [reqs:100, conc:10, rule:`"author.organization.name != 'test'"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      1.188696ms
├─ Worst:     10.743309ms
├─ Completed: 54.363295ms
├─ Workers:   0=55 1=9 2=36
└─ Errors:    0
```
#### posts100k - nested multiple relations lookup (no indexes, match-all) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20`]
```
┌─ Best:      177.257551ms
├─ Worst:     1.912586368s
├─ Completed: 13.019041777s
├─ Workers:   0=69 1=4 2=27
└─ Errors:    0
```
#### posts100k - nested multiple relations lookup (no indexes, match-all, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active = true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      3.407735ms
├─ Worst:     50.333234ms
├─ Completed: 226.907123ms
├─ Workers:   0=43 1=23 2=34
└─ Errors:    0
```
#### posts100k - nested multiple relations lookup (no indexes, at-least-one) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20`]
```
┌─ Best:      222.136173ms
├─ Worst:     2.044318781s
├─ Completed: 11.131474336s
├─ Workers:   0=48 1=40 2=12
└─ Errors:    0
```
#### posts100k - nested multiple relations lookup (no indexes, at-least-one, skipTotal) [reqs:100, conc:10, rule:`"author.permissions.active ?= true"`, query:`?perPage=20&skipTotal=1`]
```
┌─ Best:      3.331925ms
├─ Worst:     25.832031ms
├─ Completed: 167.118743ms
├─ Workers:   0=16 1=84
└─ Errors:    0
```

## Go vs JS route execution
#### JS route (high concurrency) [reqs:500, conc:500]
```
┌─ Best:      58.103497ms
├─ Worst:     2.161121485s
├─ Completed: 2.163286754s
├─ Workers:   0=143 1=150 2=207
└─ Errors:    0
```
#### Go route (high concurrency) [reqs:500, conc:500]
```
┌─ Best:      97.223148ms
├─ Worst:     2.18381004s
├─ Completed: 2.192231973s
├─ Workers:   0=219 1=121 2=160
└─ Errors:    0
```
#### JS route (medium concurrency) [reqs:500, conc:50]
```
┌─ Best:      16.904001ms
├─ Worst:     381.970333ms
├─ Completed: 1.948026608s
├─ Workers:   0=157 1=183 2=160
└─ Errors:    0
```
#### Go route (medium concurrency) [reqs:500, conc:50]
```
┌─ Best:      9.22215ms
├─ Worst:     369.760322ms
├─ Completed: 1.874815037s
├─ Workers:   0=161 1=132 2=207
└─ Errors:    0
```
#### JS route (no concurrency) [reqs:500, conc:1]
```
┌─ Best:      8.066475ms
├─ Worst:     134.534688ms
├─ Completed: 7.008597976s
├─ Workers:   0=206 1=152 2=142
└─ Errors:    0
```
#### Go route (no concurrency) [reqs:500, conc:1]
```
┌─ Best:      7.66402ms
├─ Worst:     173.269559ms
├─ Completed: 7.620534433s
├─ Workers:   0=140 1=163 2=197
└─ Errors:    0
```

## Go vs JS hooks execution
#### JS OnRecordBeforeUpdateRequest hook handler - [reqs:100, conc:10]
```
┌─ Best:      2.684815ms
├─ Worst:     21.889161ms
├─ Completed: 101.036152ms
├─ Workers:   0=72 2=28
└─ Errors:    0
```
#### Go OnRecordBeforeUpdateRequest hook handler - [reqs:100, conc:10]
```
┌─ Best:      1.192184ms
├─ Worst:     46.170405ms
├─ Completed: 169.862926ms
├─ Workers:   0=48 1=32 2=20
└─ Errors:    0
```

## Deleting records
#### deleting 100 posts10k - simple (no cascade, no rule) [conc:10, rule:`""`]
```
┌─ Best:      947.7µs
├─ Worst:     53.250291ms
├─ Completed: 155.54275ms
├─ Workers:   0=31 1=36 2=33
└─ Errors:    0
```
#### deleting 100 posts10k - simple (no cascade, with rule) [conc:10, rule:`"@request.auth.id != ''"`]
```
┌─ Best:      1.351449ms
├─ Worst:     22.542745ms
├─ Completed: 74.989227ms
├─ Workers:   0=34 1=28 2=38
└─ Errors:    0
```
#### deleting 100 posts25k - simple (no cascade, no rule) [conc:10, rule:`""`]
```
┌─ Best:      1.534579ms
├─ Worst:     25.936469ms
├─ Completed: 106.32335ms
├─ Workers:   0=34 1=36 2=30
└─ Errors:    0
```
#### deleting 100 posts25k - simple (no cascade, with rule) [conc:10, rule:`"@request.auth.id != ''"`]
```
┌─ Best:      922.443µs
├─ Worst:     65.66198ms
├─ Completed: 140.012473ms
├─ Workers:   0=30 1=36 2=34
└─ Errors:    0
```
#### deleting 100 posts50k - simple (no cascade, no rule) [conc:10, rule:`""`]
```
┌─ Best:      692.025µs
├─ Worst:     328.243866ms
├─ Completed: 412.312575ms
├─ Workers:   0=22 1=40 2=38
└─ Errors:    0
```
#### deleting 100 posts50k - simple (no cascade, with rule) [conc:10, rule:`"@request.auth.id != ''"`]
```
┌─ Best:      1.270069ms
├─ Worst:     65.639322ms
├─ Completed: 163.901839ms
├─ Workers:   0=27 1=32 2=41
└─ Errors:    0
```
#### deleting 100 posts100k - simple (no cascade, no rule) [conc:10, rule:`""`]
```
┌─ Best:      1.139305ms
├─ Worst:     279.313678ms
├─ Completed: 439.731602ms
├─ Workers:   0=28 1=37 2=35
└─ Errors:    0
```
#### deleting 100 posts100k - simple (no cascade, with rule) [conc:10, rule:`"@request.auth.id != ''"`]
```
┌─ Best:      2.386632ms
├─ Worst:     55.578092ms
├─ Completed: 179.112762ms
├─ Workers:   0=27 1=26 2=47
└─ Errors:    0
```
#### deleting 100 users - with cascade deleting all associated posts [conc:10, rule:`""`]
```
┌─ Best:      157.70106ms
├─ Worst:     5.415309653s
├─ Completed: 28.132323937s
├─ Workers:   0=46 1=12 2=42
└─ Errors:    0
```
#### deleting 100 organizations - with cascade deleting all users and associated posts [conc:10, rule:`""`]
```
┌─ Best:      383.59861ms
├─ Worst:     12.759925461s
├─ Completed: 76.65253633s
├─ Workers:   0=78 1=8 2=14
└─ Errors:    0
```

---------------------------------------------------
Completed!
