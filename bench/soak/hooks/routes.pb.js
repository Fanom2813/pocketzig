routerAdd("GET", "/h/small", (e) => e.json(200, { hello: "world", n: 1 }))
routerAdd("GET", "/h/json", (e) => {
  const rows = []
  for (let i = 0; i < 100; i++) rows.push({ id: i, title: "Post number " + i, tags: ["a", "b"], ok: i % 2 === 0, price: i * 3 })
  const back = JSON.parse(JSON.stringify(rows))
  let sum = 0
  for (const r of back) sum += r.price
  return e.json(200, { sum: sum, count: back.length })
})
routerAdd("GET", "/h/loop", (e) => {
  let x = 0
  for (let i = 0; i < 100000; i++) x = (x * 31 + i) % 1000003
  return e.json(200, { x: x })
})
