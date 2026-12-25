import * as T from 'three'

export function pin(
  element: HTMLElement,
  surface: T.Object3D,
  { width, height, span }: { width: number; height: number; span: number },
) {
  element.style.width = `${width}px`
  element.style.height = `${height}px`
  const scale = span / width
  const local = new T.Matrix4()
    .makeScale(scale, -scale, 1)
    .multiply(new T.Matrix4().makeTranslation(-width / 2, -height / 2, 0))
  const matrix = new T.Matrix4()
  return (camera: T.PerspectiveCamera) => {
    const x = innerWidth / 2
    const y = innerHeight / 2
    surface.updateWorldMatrix(true, false)
    matrix
      .set(x, 0, 0, x, 0, -y, 0, y, 0, 0, 1, 0, 0, 0, 0, 1)
      .multiply(camera.projectionMatrix)
      .multiply(camera.matrixWorldInverse)
      .multiply(surface.matrixWorld)
      .multiply(local)
    element.style.transform = `matrix3d(${matrix.elements.join()})`
  }
}
