import assert from "node:assert/strict"
import test from "node:test"
import { checkPages } from "../src/showcase/demo-data.ts"
import { chapters, duration, frameAt, passedTime, undoTime, redoTime } from "../src/showcase/story.ts"
import { createTimeline, initialPose, poseKeys } from "../src/showcase/timeline.ts"

test("each chapter opens on a usable frame, including when seeking backwards", () => {
  for (const chapter of [...chapters].reverse()) {
    assert.equal(frameAt(chapter.preview).chapter.id, chapter.id)
  }
  const results = time => checkPages(frameAt(time).applied).map(c => c.actual)
  assert.deepEqual(results(redoTime), [0, 2, 3])
  assert.deepEqual(results(undoTime), [0, 2, 2])
  assert.equal(frameAt(undoTime).passed, false)
  assert.deepEqual(results(passedTime), [0, 2, 3])
  assert.equal(frameAt(passedTime).passed, true)
  assert.deepEqual(results(19), [0, 2, 2])
})

test("the camera and separated layers rewind to the same pose and loop seamlessly", () => {
  const { timeline, pose } = createTimeline()
  function at(seconds) {
    timeline.time(seconds)
    return Object.fromEntries(poseKeys.map(key => [key, pose[key]]))
  }
  try {
    const kernel = at(11.5)
    assert.equal(kernel.panels, 1)
    assert.equal(at(19).panels, 0)
    assert.equal(at(25).panels, 1)
    assert.deepEqual(at(11.5), kernel)
    assert.equal(timeline.duration(), duration)
    assert.deepEqual(at(duration), initialPose)
    assert.deepEqual(at(0), initialPose)
  } finally {
    timeline.kill()
  }
})
