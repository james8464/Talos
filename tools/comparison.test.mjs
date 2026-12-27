import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { runInNewContext } from 'node:vm'

// Exercise the actual inline script so the worksheet stays a single downloadable file.
const html = readFileSync(new URL('../comparison.html', import.meta.url), 'utf8')
const source = html.match(/<script id="comparison-core">([\s\S]+?)<\/script>/)[1]
const { cases, newTrial, editReply, complete, score, hide, report } = runInNewContext(
  source + '\n;({cases, newTrial, editReply, complete, score, hide, report})',
)

test('each exercise has two examples, a reference and three independent checks', () => {
  assert.equal(new Set(cases.map((item) => item.id)).size, 3)
  for (const example of cases) {
    assert.ok(example.prompt && example.reference)
    assert.equal(example.answers.length, 2)
    assert.equal(example.checks.length, 3)
    assert.ok(newTrial(example).replies.every((reply) => !reply.text))
    const trial = newTrial(example, true)
    assert.ok(trial.replies.every((reply) => reply.text))
    assert.equal(complete(trial), false)
    trial.replies[0].marks.fill(true)
    trial.replies[1].marks.fill(false)
    assert.equal(complete(trial), true)
    assert.equal(score(trial.replies[0]), 3)
    assert.equal(score(trial.replies[1]), 0)
  }
})

test('editing one reply clears only that score', () => {
  const trial = newTrial(cases[0], true)
  for (const reply of trial.replies) reply.marks.fill(true)
  editReply(trial.replies[0], 'Different reasoning')
  assert.equal(complete(trial), false)
  assert.equal(score(trial.replies[0]), 0)
  assert.equal(score(trial.replies[1]), 3)
  assert.throws(() => report(cases[0], trial, false))
})

test('blind rounds clear prior notes and cannot export until the labels are revealed', () => {
  const trial = newTrial(cases[1], true)
  trial.notes = 'old thoughts'
  for (const reply of trial.replies) reply.marks.fill(true)
  hide(trial)
  assert.equal(trial.notes, '')
  assert.ok(trial.replies.every((reply) => reply.marks.every((value) => value === null)))
  assert.deepEqual([...trial.order].sort(), [0, 1])
  for (const reply of trial.replies) reply.marks.fill(false)
  assert.throws(() => report(cases[1], trial, true))
})

test('a shuffled result keeps the right names and leaves private text out by default', () => {
  const trial = newTrial(cases[2], true)
  trial.order = [1, 0]
  trial.replies[1].marks.fill(true)
  trial.replies[0].marks.fill(false)
  trial.notes = 'private notes'
  const withoutText = report(cases[2], trial)
  assert.equal(withoutText.replies[0].label, 'Sample B')
  assert.equal(withoutText.replies[0].score, 3)
  assert.ok(!('notes' in withoutText))
  assert.ok(withoutText.replies.every((reply) => !('text' in reply)))
  const all = report(cases[2], trial, true)
  assert.equal(all.notes, trial.notes)
  assert.equal(all.replies[0].text, cases[2].answers[1])
})

test('worksheet needs no external resources or persistent storage', () => {
  assert.doesNotMatch(
    html,
    /\b(?:fetch|XMLHttpRequest|localStorage|sessionStorage|sendBeacon|indexedDB)\b|\bsrc\s*=/i,
  )
})
