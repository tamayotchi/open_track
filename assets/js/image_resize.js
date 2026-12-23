const RESIZABLE_MIME_TYPES = new Set(["image/jpeg", "image/png", "image/webp"])

const MIME_TO_EXT = {
  "image/webp": ".webp",
  "image/jpeg": ".jpg",
  "image/png": ".png",
}

const DEFAULT_QUALITY = 0.82
const DEFAULT_MIN_BYTES = 150_000

/**
 * Compute proportional target dimensions so max(width, height) <= maxDim.
 * Never upscales images that are already within maxDim.
 */
export function computeTargetDimensions(width, height, maxDim) {
  if (
    !Number.isFinite(width) ||
    !Number.isFinite(height) ||
    !Number.isFinite(maxDim) ||
    width <= 0 ||
    height <= 0 ||
    maxDim <= 0
  ) {
    return {
      width: Math.max(0, Math.round(Number.isFinite(width) ? width : 0)),
      height: Math.max(0, Math.round(Number.isFinite(height) ? height : 0)),
    }
  }

  const roundedWidth = Math.round(width)
  const roundedHeight = Math.round(height)
  const limit = Math.round(maxDim)

  if (roundedWidth <= limit && roundedHeight <= limit) {
    return {width: roundedWidth, height: roundedHeight}
  }

  if (roundedWidth >= roundedHeight) {
    return {
      width: limit,
      height: Math.max(1, Math.round((roundedHeight * limit) / roundedWidth)),
    }
  }

  return {
    width: Math.max(1, Math.round((roundedWidth * limit) / roundedHeight)),
    height: limit,
  }
}

/**
 * Return true when a File is a supported raster image at or above minBytes.
 * Non-image MIME types and already-small files are skipped so server-side
 * LiveView validation and tiny uploads pass through untouched.
 */
export function shouldResizeFile(file, options = {}) {
  if (!file || typeof file !== "object") return false
  if (!RESIZABLE_MIME_TYPES.has(file.type)) return false
  if (typeof file.size !== "number" || !Number.isFinite(file.size)) return false

  const minBytes =
    Number.isFinite(options.minBytes) && options.minBytes >= 0
      ? options.minBytes
      : DEFAULT_MIN_BYTES

  return file.size >= minBytes
}

/**
 * Update a filename's extension to match the encoded output MIME type.
 */
export function resizedFilename(name, mimeType) {
  const ext = MIME_TO_EXT[mimeType]
  if (!ext) return typeof name === "string" && name.trim() !== "" ? name.trim() : "image"

  const safeName = typeof name === "string" && name.trim() !== "" ? name.trim() : "image"
  const dotIndex = safeName.lastIndexOf(".")
  const base = dotIndex > 0 ? safeName.slice(0, dotIndex) : safeName
  return `${base}${ext}`
}

/**
 * Parse resize configuration from an <input type="file"> element's data-* attributes.
 */
export function readResizeOptions(input) {
  if (!input || !input.dataset) return null

  const maxDim = Number.parseInt(input.dataset.resizeMaxDim, 10)
  if (!Number.isFinite(maxDim) || maxDim <= 0) return null

  const rawQuality = Number.parseFloat(input.dataset.resizeQuality)
  const quality =
    Number.isFinite(rawQuality) && rawQuality > 0 && rawQuality <= 1
      ? rawQuality
      : DEFAULT_QUALITY

  const rawMinBytes = Number.parseInt(input.dataset.resizeMinBytes, 10)
  const minBytes =
    Number.isFinite(rawMinBytes) && rawMinBytes >= 0
      ? rawMinBytes
      : DEFAULT_MIN_BYTES

  return {maxDim, quality, minBytes}
}

async function decodeImage(file, env) {
  const createBitmap =
    "createImageBitmap" in env ? env.createImageBitmap : globalThis.createImageBitmap

  if (typeof createBitmap === "function") {
    try {
      const bitmap = await createBitmap(file)
      if (bitmap && bitmap.width > 0 && bitmap.height > 0) {
        return {
          source: bitmap,
          width: bitmap.width,
          height: bitmap.height,
          cleanup: () => {
            if (typeof bitmap.close === "function") bitmap.close()
          },
        }
      }
      if (bitmap && typeof bitmap.close === "function") bitmap.close()
    } catch {
      // Fall through to <img> decoding when createImageBitmap fails or isn't supported for this input.
    }
  }

  if (typeof env.loadImage === "function") {
    const img = await env.loadImage(file)
    const width = img?.naturalWidth || img?.width || 0
    const height = img?.naturalHeight || img?.height || 0
    if (!img || width <= 0 || height <= 0) {
      throw new Error("Could not decode image dimensions")
    }
    return {source: img, width, height, cleanup: () => {}}
  }

  const ImageCtor = "Image" in env ? env.Image : globalThis.Image
  const urlApi = "URL" in env ? env.URL : globalThis.URL
  if (
    typeof ImageCtor !== "function" ||
    !urlApi ||
    typeof urlApi.createObjectURL !== "function"
  ) {
    throw new Error("Browser image decoding APIs are unavailable")
  }

  const objectUrl = urlApi.createObjectURL(file)
  try {
    const img = await new Promise((resolve, reject) => {
      const el = new ImageCtor()
      el.onload = () => resolve(el)
      el.onerror = () => reject(new Error("Image decode failed"))
      el.src = objectUrl
    })
    const width = img.naturalWidth || img.width || 0
    const height = img.naturalHeight || img.height || 0
    if (width <= 0 || height <= 0) {
      throw new Error("Decoded image has empty dimensions")
    }
    return {
      source: img,
      width,
      height,
      cleanup: () => {
        if (typeof urlApi.revokeObjectURL === "function") {
          urlApi.revokeObjectURL(objectUrl)
        }
      },
    }
  } catch (error) {
    if (typeof urlApi.revokeObjectURL === "function") {
      urlApi.revokeObjectURL(objectUrl)
    }
    throw error
  }
}

function encodeCanvas(canvas, mimeType, quality) {
  if (typeof canvas.toBlob !== "function") {
    return Promise.resolve(null)
  }

  return new Promise((resolve) => {
    try {
      canvas.toBlob((blob) => resolve(blob || null), mimeType, quality)
    } catch {
      resolve(null)
    }
  })
}

function createCanvasElement(env) {
  if (typeof env.createCanvas === "function") {
    return env.createCanvas()
  }
  const doc = env.document || globalThis.document
  if (doc && typeof doc.createElement === "function") {
    return doc.createElement("canvas")
  }
  return null
}

/**
 * Resize and compress a raster image File into WebP (with JPEG fallback).
 * Returns the original File whenever compression is skipped, unavailable,
 * fails to decode, or produces a file that is not smaller than the original.
 */
export async function resizeImageFile(file, options = {}, env = {}) {
  if (!shouldResizeFile(file, options)) return file

  const maxDim = options.maxDim
  if (!Number.isFinite(maxDim) || maxDim <= 0) return file

  const quality =
    Number.isFinite(options.quality) && options.quality > 0 && options.quality <= 1
      ? options.quality
      : DEFAULT_QUALITY

  const FileCtor = "File" in env ? env.File : globalThis.File
  if (typeof FileCtor !== "function") return file

  let decoded = null
  let canvas = null

  try {
    decoded = await decodeImage(file, env)
    const target = computeTargetDimensions(decoded.width, decoded.height, maxDim)
    if (target.width <= 0 || target.height <= 0) return file

    canvas = createCanvasElement(env)
    if (!canvas || typeof canvas.getContext !== "function") return file

    canvas.width = target.width
    canvas.height = target.height

    const ctx = canvas.getContext("2d")
    if (!ctx || typeof ctx.drawImage !== "function") return file

    ctx.imageSmoothingEnabled = true
    if ("imageSmoothingQuality" in ctx) {
      ctx.imageSmoothingQuality = "high"
    }
    ctx.drawImage(decoded.source, 0, 0, target.width, target.height)

    let blob = await encodeCanvas(canvas, "image/webp", quality)
    if (!blob || blob.type !== "image/webp" || blob.size <= 0) {
      blob = await encodeCanvas(canvas, "image/jpeg", quality)
    }

    if (!blob || !RESIZABLE_MIME_TYPES.has(blob.type) || blob.size <= 0) {
      return file
    }

    if (blob.size >= file.size) {
      return file
    }

    return new FileCtor([blob], resizedFilename(file.name, blob.type), {
      type: blob.type,
      lastModified: typeof file.lastModified === "number" ? file.lastModified : Date.now(),
    })
  } catch {
    return file
  } finally {
    if (decoded) decoded.cleanup()
    if (canvas) {
      canvas.width = 0
      canvas.height = 0
    }
  }
}

function isResizableInput(element) {
  return Boolean(
    element &&
      element.tagName === "INPUT" &&
      element.type === "file" &&
      element.dataset &&
      element.dataset.resizeMaxDim,
  )
}

function sameFileList(a, b) {
  if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false
  }
  return true
}

/**
 * Register capture-phase listeners on `doc` to progressively resize images on
 * `input[type="file"][data-resize-max-dim]` (and associated `[phx-drop-target]`
 * dropzones) before Phoenix LiveView reads `input.files`.
 */
export function setupImageResize(doc = document, env = {}) {
  if (!doc || typeof doc.addEventListener !== "function") return () => {}

  const bypassInputs = new WeakSet()
  const inFlightTokens = new WeakMap()
  const inFlightFiles = new WeakMap()

  const resizeFn = typeof env.resizeImageFile === "function" ? env.resizeImageFile : resizeImageFile

  const getDataTransferCtor = () =>
    "DataTransfer" in env ? env.DataTransfer : globalThis.DataTransfer

  const getEventCtor = () => ("Event" in env ? env.Event : globalThis.Event)

  const dispatchBypassed = (input) => {
    const EventCtor = getEventCtor()
    if (typeof EventCtor !== "function") return

    bypassInputs.add(input)
    try {
      input.dispatchEvent(new EventCtor("input", {bubbles: true}))
      input.dispatchEvent(new EventCtor("change", {bubbles: true}))
    } finally {
      bypassInputs.delete(input)
    }
  }

  const processInputFiles = async (input, files, options, {forceAssign}) => {
    const token = (inFlightTokens.get(input) || 0) + 1
    inFlightTokens.set(input, token)
    inFlightFiles.set(input, files)

    let outputFiles = files
    let changed = false

    try {
      outputFiles = await Promise.all(
        files.map(async (file) => {
          if (!shouldResizeFile(file, options)) return file
          try {
            const resized = await resizeFn(file, options, env)
            if (resized && resized !== file && resized.size < file.size) {
              changed = true
              return resized
            }
          } catch {
            // Fall back to the original file if resizing fails.
          }
          return file
        }),
      )
    } finally {
      if (inFlightTokens.get(input) === token) {
        inFlightFiles.delete(input)
      }
    }

    if (inFlightTokens.get(input) !== token) return
    if (input.isConnected === false) return

    if (changed || forceAssign) {
      const DataTransferCtor = getDataTransferCtor()
      if (typeof DataTransferCtor === "function") {
        try {
          const dt = new DataTransferCtor()
          for (const file of outputFiles) {
            dt.items.add(file)
          }
          input.files = dt.files
        } catch {
          // Keep original input.files when assigning FileList fails.
        }
      }
    }

    dispatchBypassed(input)
  }

  const handleFileEvent = (event) => {
    const input = event.target
    if (!isResizableInput(input)) return
    if (bypassInputs.has(input)) return

    const options = readResizeOptions(input)
    if (!options) return

    const files = Array.from(input.files || [])
    if (files.length === 0) return

    // Suppress the browser's follow-up "change" event while the initial "input"
    // event's resize is still running for the exact same file selection.
    if (inFlightFiles.has(input) && sameFileList(inFlightFiles.get(input), files)) {
      event.stopImmediatePropagation()
      event.stopPropagation()
      return
    }

    if (!files.some((file) => shouldResizeFile(file, options))) return
    if (typeof getDataTransferCtor() !== "function") return

    event.stopImmediatePropagation()
    event.stopPropagation()

    void processInputFiles(input, files, options, {forceAssign: false})
  }

  const handleDropEvent = (event) => {
    const dropzone =
      event.target && typeof event.target.closest === "function"
        ? event.target.closest("[phx-drop-target]")
        : null
    if (!dropzone) return

    const targetId =
      typeof dropzone.getAttribute === "function"
        ? dropzone.getAttribute("phx-drop-target")
        : null
    const input = targetId && typeof doc.getElementById === "function" ? doc.getElementById(targetId) : null
    if (!isResizableInput(input) || input.disabled) return

    const options = readResizeOptions(input)
    if (!options) return

    const files = Array.from(event.dataTransfer?.files || [])
    if (files.length === 0) return
    if (!files.some((file) => shouldResizeFile(file, options))) return
    if (typeof getDataTransferCtor() !== "function") return

    event.preventDefault()
    event.stopImmediatePropagation()
    event.stopPropagation()
    dropzone.classList?.remove("phx-drop-target-active")

    void processInputFiles(input, files, options, {forceAssign: true})
  }

  doc.addEventListener("input", handleFileEvent, true)
  doc.addEventListener("change", handleFileEvent, true)
  doc.addEventListener("drop", handleDropEvent, true)

  return () => {
    doc.removeEventListener("input", handleFileEvent, true)
    doc.removeEventListener("change", handleFileEvent, true)
    doc.removeEventListener("drop", handleDropEvent, true)
  }
}
