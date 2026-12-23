import assert from "node:assert/strict"
import {describe, it} from "node:test"
import {
  computeTargetDimensions,
  readResizeOptions,
  resizeImageFile,
  resizedFilename,
  setupImageResize,
  shouldResizeFile,
} from "../../assets/js/image_resize.js"

function makeFakeFile({name, type, size, lastModified = 1_700_000_000_000}) {
  return {name, type, size, lastModified}
}

class FakeFile {
  constructor(parts, name, options = {}) {
    this.parts = parts
    this.name = name
    this.type = options.type || ""
    this.lastModified = options.lastModified || 0
    this.size = parts.reduce((sum, part) => sum + (part.size ?? part.length ?? 0), 0)
  }
}

class FakeDataTransfer {
  constructor() {
    this._files = []
    this.items = {
      add: (file) => {
        this._files.push(file)
      },
    }
  }

  get files() {
    return [...this._files]
  }
}

class FakeEvent {
  constructor(type, options = {}) {
    this.type = type
    this.bubbles = Boolean(options.bubbles)
    this.defaultPrevented = false
    this.propagationStopped = false
    this.immediatePropagationStopped = false
    this.target = options.target || null
    this.dataTransfer = options.dataTransfer || null
  }

  preventDefault() {
    this.defaultPrevented = true
  }

  stopPropagation() {
    this.propagationStopped = true
  }

  stopImmediatePropagation() {
    this.immediatePropagationStopped = true
    this.propagationStopped = true
  }
}

function createFakeDocument() {
  const captureListeners = new Map()
  const bubbleListeners = new Map()
  const elementsById = new Map()

  const add = (map, type, fn) => {
    if (!map.has(type)) map.set(type, [])
    map.get(type).push(fn)
  }

  const remove = (map, type, fn) => {
    if (!map.has(type)) return
    map.set(
      type,
      map.get(type).filter((entry) => entry !== fn),
    )
  }

  const doc = {
    addEventListener(type, fn, capture = false) {
      add(capture ? captureListeners : bubbleListeners, type, fn)
    },
    removeEventListener(type, fn, capture = false) {
      remove(capture ? captureListeners : bubbleListeners, type, fn)
    },
    getElementById(id) {
      return elementsById.get(id) || null
    },
    registerElement(id, el) {
      elementsById.set(id, el)
    },
    dispatch(event, target) {
      event.target = target

      for (const fn of [...(captureListeners.get(event.type) || [])]) {
        if (event.immediatePropagationStopped) break
        fn(event)
      }
      if (event.propagationStopped) return

      for (const fn of [...(target._listeners?.get(event.type) || [])]) {
        if (event.immediatePropagationStopped) break
        fn(event)
      }
      if (event.propagationStopped || !event.bubbles) return

      for (const fn of [...(bubbleListeners.get(event.type) || [])]) {
        if (event.immediatePropagationStopped) break
        fn(event)
      }
    },
  }

  return doc
}

function createFakeFileInput(doc, {id = "upload-1", dataset = {}, files = [], disabled = false} = {}) {
  const input = {
    id,
    tagName: "INPUT",
    type: "file",
    disabled,
    isConnected: true,
    dataset,
    files,
    _listeners: new Map(),
    addEventListener(type, fn) {
      if (!this._listeners.has(type)) this._listeners.set(type, [])
      this._listeners.get(type).push(fn)
    },
    dispatchEvent(event) {
      doc.dispatch(event, this)
      return !event.defaultPrevented
    },
  }
  doc.registerElement(id, input)
  return input
}

function flushMicrotasks() {
  return new Promise((resolve) => setTimeout(resolve, 0))
}

describe("computeTargetDimensions", () => {
  it("scales landscape images proportionally so width equals maxDim", () => {
    assert.deepEqual(computeTargetDimensions(4000, 3000, 1280), {width: 1280, height: 960})
  })

  it("scales portrait images proportionally so height equals maxDim", () => {
    assert.deepEqual(computeTargetDimensions(3000, 4000, 1280), {width: 960, height: 1280})
  })

  it("scales square avatars down to maxDim", () => {
    assert.deepEqual(computeTargetDimensions(2048, 2048, 512), {width: 512, height: 512})
  })

  it("never upscales images already within maxDim", () => {
    assert.deepEqual(computeTargetDimensions(800, 600, 1280), {width: 800, height: 600})
    assert.deepEqual(computeTargetDimensions(512, 512, 512), {width: 512, height: 512})
  })

  it("clamps extreme aspect ratios to at least 1px on the shorter side", () => {
    assert.deepEqual(computeTargetDimensions(10_000, 1, 1280), {width: 1280, height: 1})
  })
})

describe("shouldResizeFile", () => {
  it("accepts supported raster images at or above minBytes", () => {
    for (const type of ["image/jpeg", "image/png", "image/webp"]) {
      assert.equal(shouldResizeFile(makeFakeFile({name: "a.img", type, size: 150_000})), true)
      assert.equal(shouldResizeFile(makeFakeFile({name: "a.img", type, size: 5_000_000})), true)
    }
  })

  it("skips already-small images below minBytes", () => {
    assert.equal(
      shouldResizeFile(makeFakeFile({name: "tiny.jpg", type: "image/jpeg", size: 149_999})),
      false,
    )
    assert.equal(
      shouldResizeFile(makeFakeFile({name: "tiny.jpg", type: "image/jpeg", size: 100}), {
        minBytes: 0,
      }),
      true,
    )
  })

  it("skips non-image and unsupported MIME types so server validation runs", () => {
    for (const type of ["text/plain", "application/pdf", "image/gif", "image/svg+xml", ""]) {
      assert.equal(
        shouldResizeFile(makeFakeFile({name: "notes.txt", type, size: 500_000})),
        false,
      )
    }
  })
})

describe("resizedFilename", () => {
  it("replaces extensions to match the encoded MIME type", () => {
    assert.equal(resizedFilename("IMG_1234.JPG", "image/webp"), "IMG_1234.webp")
    assert.equal(resizedFilename("my.lunch.photo.png", "image/webp"), "my.lunch.photo.webp")
    assert.equal(resizedFilename("avatar.webp", "image/jpeg"), "avatar.jpg")
    assert.equal(resizedFilename("photo", "image/webp"), "photo.webp")
    assert.equal(resizedFilename(".hidden", "image/webp"), ".hidden.webp")
    assert.equal(resizedFilename("", "image/webp"), "image.webp")
  })
})

describe("readResizeOptions", () => {
  it("parses data-resize-* attributes with defaults", () => {
    assert.deepEqual(readResizeOptions({dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"}}), {
      maxDim: 1280,
      quality: 0.82,
      minBytes: 150_000,
    })

    assert.deepEqual(
      readResizeOptions({dataset: {resizeMaxDim: "512", resizeMinBytes: "50000"}}),
      {
        maxDim: 512,
        quality: 0.82,
        minBytes: 50_000,
      },
    )

    assert.equal(readResizeOptions({dataset: {}}), null)
    assert.equal(readResizeOptions({dataset: {resizeMaxDim: "0"}}), null)
  })
})

describe("resizeImageFile", () => {
  function makeMockCanvas(encodeImpl) {
    const drawCalls = []
    const ctx = {
      imageSmoothingEnabled: false,
      imageSmoothingQuality: "low",
      drawImage(...args) {
        drawCalls.push(args)
      },
    }
    const canvas = {
      width: 0,
      height: 0,
      drawCalls,
      ctx,
      getContext(kind) {
        return kind === "2d" ? ctx : null
      },
      toBlob(cb, mimeType, quality) {
        cb(encodeImpl({mimeType, quality, width: canvas.width, height: canvas.height}))
      },
    }
    return canvas
  }

  it("resizes via createImageBitmap, encodes to WebP, closes bitmap, and clears canvas", async () => {
    const original = makeFakeFile({name: "IMG_001.JPG", type: "image/jpeg", size: 6_000_000})
    let closed = false
    const canvas = makeMockCanvas(({mimeType}) => ({type: mimeType, size: 140_000}))

    const result = await resizeImageFile(
      original,
      {maxDim: 1280, quality: 0.82},
      {
        File: FakeFile,
        createImageBitmap: async () => ({
          width: 4000,
          height: 3000,
          close() {
            closed = true
          },
        }),
        createCanvas: () => canvas,
      },
    )

    assert.equal(closed, true)
    assert.equal(canvas.drawCalls.length, 1)
    assert.deepEqual(canvas.drawCalls[0].slice(1), [0, 0, 1280, 960])
    assert.equal(canvas.ctx.imageSmoothingEnabled, true)
    assert.equal(canvas.ctx.imageSmoothingQuality, "high")
    assert.equal(canvas.width, 0)
    assert.equal(canvas.height, 0)
    assert.equal(result.name, "IMG_001.webp")
    assert.equal(result.type, "image/webp")
    assert.equal(result.size, 140_000)
    assert.equal(result.lastModified, original.lastModified)
  })

  it("falls back to image/jpeg when WebP encoding is unsupported (canvas returns image/png)", async () => {
    const original = makeFakeFile({name: "lunch.png", type: "image/png", size: 2_500_000})
    const attemptedTypes = []
    const canvas = makeMockCanvas(({mimeType}) => {
      attemptedTypes.push(mimeType)
      if (mimeType === "image/webp") return {type: "image/png", size: 900_000}
      return {type: "image/jpeg", size: 180_000}
    })

    const result = await resizeImageFile(
      original,
      {maxDim: 1280, quality: 0.82},
      {
        File: FakeFile,
        createImageBitmap: async () => ({width: 2560, height: 1920, close() {}}),
        createCanvas: () => canvas,
      },
    )

    assert.deepEqual(attemptedTypes, ["image/webp", "image/jpeg"])
    assert.equal(result.name, "lunch.jpg")
    assert.equal(result.type, "image/jpeg")
    assert.equal(result.size, 180_000)
  })

  it("falls back to <img> decoding when createImageBitmap is unavailable and revokes object URL", async () => {
    const original = makeFakeFile({name: "avatar.jpg", type: "image/jpeg", size: 900_000})
    const revoked = []
    const canvas = makeMockCanvas(({mimeType}) => ({type: mimeType, size: 60_000}))

    class FakeImage {
      set src(url) {
        this._src = url
        this.naturalWidth = 1024
        this.naturalHeight = 1024
        queueMicrotask(() => this.onload?.())
      }
    }

    const result = await resizeImageFile(
      original,
      {maxDim: 512, quality: 0.82},
      {
        File: FakeFile,
        createImageBitmap: undefined,
        Image: FakeImage,
        URL: {
          createObjectURL: () => "blob:mock-avatar",
          revokeObjectURL: (url) => revoked.push(url),
        },
        createCanvas: () => canvas,
      },
    )

    assert.deepEqual(revoked, ["blob:mock-avatar"])
    assert.deepEqual(canvas.drawCalls[0].slice(1), [0, 0, 512, 512])
    assert.equal(result.name, "avatar.webp")
    assert.equal(result.size, 60_000)
  })

  it("returns the original file when compressed output is not smaller", async () => {
    const original = makeFakeFile({name: "already-tiny.webp", type: "image/webp", size: 180_000})
    const canvas = makeMockCanvas(({mimeType}) => ({type: mimeType, size: 195_000}))

    const result = await resizeImageFile(
      original,
      {maxDim: 1280, quality: 0.82},
      {
        File: FakeFile,
        createImageBitmap: async () => ({width: 1000, height: 800, close() {}}),
        createCanvas: () => canvas,
      },
    )

    assert.strictEqual(result, original)
  })

  it("returns the original file transparently on decode failure", async () => {
    const original = makeFakeFile({name: "corrupt.png", type: "image/png", size: 500_000})

    const result = await resizeImageFile(
      original,
      {maxDim: 1280, quality: 0.82},
      {
        File: FakeFile,
        createImageBitmap: async () => {
          throw new Error("Invalid image data")
        },
        Image: undefined,
      },
    )

    assert.strictEqual(result, original)
  })
})

describe("setupImageResize", () => {
  it("intercepts input+change once, replaces input.files via DataTransfer, and re-dispatches without recursion", async () => {
    const doc = createFakeDocument()
    const bigFile = makeFakeFile({name: "dinner.jpg", type: "image/jpeg", size: 5_000_000})
    const smallWebp = makeFakeFile({name: "dinner.webp", type: "image/webp", size: 135_000})
    const input = createFakeFileInput(doc, {
      dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"},
      files: [bigFile],
    })

    let resizeCalls = 0
    const receivedBubbleEvents = []
    doc.addEventListener("input", (e) => receivedBubbleEvents.push({type: e.type, files: [...e.target.files]}))
    doc.addEventListener("change", (e) => receivedBubbleEvents.push({type: e.type, files: [...e.target.files]}))

    const teardown = setupImageResize(doc, {
      DataTransfer: FakeDataTransfer,
      Event: FakeEvent,
      resizeImageFile: async () => {
        resizeCalls += 1
        return smallWebp
      },
    })

    // Simulate a real browser firing "input" immediately followed by "change".
    input.dispatchEvent(new FakeEvent("input", {bubbles: true}))
    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))

    assert.equal(receivedBubbleEvents.length, 0)
    await flushMicrotasks()

    assert.equal(resizeCalls, 1)
    assert.deepEqual(input.files, [smallWebp])
    assert.equal(receivedBubbleEvents.length, 2)
    assert.deepEqual(
      receivedBubbleEvents.map((e) => e.type),
      ["input", "change"],
    )
    assert.deepEqual(receivedBubbleEvents[0].files, [smallWebp])
    assert.deepEqual(receivedBubbleEvents[1].files, [smallWebp])

    teardown()
  })

  it("lets non-image files and small images pass straight through untouched", async () => {
    const doc = createFakeDocument()
    const textFile = makeFakeFile({name: "notes.txt", type: "text/plain", size: 500_000})
    const tinyPng = makeFakeFile({name: "icon.png", type: "image/png", size: 20_000})
    const input = createFakeFileInput(doc, {
      dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"},
      files: [textFile],
    })

    let resizeCalls = 0
    const bubbleEvents = []
    doc.addEventListener("change", (e) => bubbleEvents.push(e.target.files[0]))

    const teardown = setupImageResize(doc, {
      DataTransfer: FakeDataTransfer,
      Event: FakeEvent,
      resizeImageFile: async () => {
        resizeCalls += 1
        return tinyPng
      },
    })

    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))
    input.files = [tinyPng]
    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))
    await flushMicrotasks()

    assert.equal(resizeCalls, 0)
    assert.deepEqual(bubbleEvents, [textFile, tinyPng])

    teardown()
  })

  it("lets the original file pass through if DataTransfer is unavailable or resize throws", async () => {
    const doc = createFakeDocument()
    const bigFile = makeFakeFile({name: "plate.jpg", type: "image/jpeg", size: 4_000_000})
    const input = createFakeFileInput(doc, {
      dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"},
      files: [bigFile],
    })

    const received = []
    doc.addEventListener("change", (e) => received.push(e.target.files[0]))

    // Case 1: DataTransfer missing
    const teardown1 = setupImageResize(doc, {DataTransfer: undefined, Event: FakeEvent})
    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))
    assert.deepEqual(received, [bigFile])
    teardown1()

    // Case 2: resize throws
    received.length = 0
    const teardown2 = setupImageResize(doc, {
      DataTransfer: FakeDataTransfer,
      Event: FakeEvent,
      resizeImageFile: async () => {
        throw new Error("canvas failure")
      },
    })
    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))
    await flushMicrotasks()
    assert.deepEqual(received, [bigFile])
    teardown2()
  })

  it("handles phx-drop-target drop events by resizing dropped files and dispatching input+change", async () => {
    const doc = createFakeDocument()
    const bigFile = makeFakeFile({name: "dropped.jpg", type: "image/jpeg", size: 3_000_000})
    const smallWebp = makeFakeFile({name: "dropped.webp", type: "image/webp", size: 110_000})
    const input = createFakeFileInput(doc, {
      id: "phx-upload-ref-1",
      dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"},
      files: [],
    })

    const removedClasses = []
    const dropzone = {
      classList: {
        remove(name) {
          removedClasses.push(name)
        },
      },
      getAttribute(attr) {
        return attr === "phx-drop-target" ? "phx-upload-ref-1" : null
      },
      closest(selector) {
        return selector === "[phx-drop-target]" ? this : null
      },
    }

    const bubbleTypes = []
    doc.addEventListener("input", (e) => bubbleTypes.push(e.type))
    doc.addEventListener("change", (e) => bubbleTypes.push(e.type))

    const teardown = setupImageResize(doc, {
      DataTransfer: FakeDataTransfer,
      Event: FakeEvent,
      resizeImageFile: async () => smallWebp,
    })

    const dropEvent = new FakeEvent("drop", {
      bubbles: true,
      dataTransfer: {files: [bigFile]},
    })
    doc.dispatch(dropEvent, dropzone)

    assert.equal(dropEvent.defaultPrevented, true)
    assert.equal(dropEvent.propagationStopped, true)
    assert.deepEqual(removedClasses, ["phx-drop-target-active"])

    await flushMicrotasks()

    assert.deepEqual(input.files, [smallWebp])
    assert.deepEqual(bubbleTypes, ["input", "change"])

    teardown()
  })

  it("ignores stale async results when a newer file selection supersedes an in-flight resize", async () => {
    const doc = createFakeDocument()
    const firstFile = makeFakeFile({name: "first.jpg", type: "image/jpeg", size: 4_000_000})
    const secondFile = makeFakeFile({name: "second.jpg", type: "image/jpeg", size: 4_000_000})
    const firstResized = makeFakeFile({name: "first.webp", type: "image/webp", size: 120_000})
    const secondResized = makeFakeFile({name: "second.webp", type: "image/webp", size: 115_000})

    const input = createFakeFileInput(doc, {
      dataset: {resizeMaxDim: "1280", resizeQuality: "0.82"},
      files: [firstFile],
    })

    let resolveFirst
    let resolveSecond
    const receivedChanges = []
    doc.addEventListener("change", (e) => receivedChanges.push(e.target.files[0]))

    const teardown = setupImageResize(doc, {
      DataTransfer: FakeDataTransfer,
      Event: FakeEvent,
      resizeImageFile: (file) =>
        new Promise((resolve) => {
          if (file === firstFile) resolveFirst = () => resolve(firstResized)
          else resolveSecond = () => resolve(secondResized)
        }),
    })

    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))
    input.files = [secondFile]
    input.dispatchEvent(new FakeEvent("change", {bubbles: true}))

    resolveSecond()
    await flushMicrotasks()
    resolveFirst()
    await flushMicrotasks()

    assert.deepEqual(input.files, [secondResized])
    assert.deepEqual(receivedChanges, [secondResized])

    teardown()
  })
})
