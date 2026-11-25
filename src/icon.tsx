type IconData = typeof import("@hugeicons/core-free-icons/Add01Icon").default;
const svgNamespace = "http://www.w3.org/2000/svg";

export function Icon(props: { icon: IconData; class?: string }) {
  return <svg class={props.class} viewBox="0 0 24 24" fill="none" aria-hidden="true">
    {props.icon.map(([tag, attributes]) => {
      const shape = document.createElementNS(svgNamespace, tag);
      for (const [name, value] of Object.entries(attributes)) {
        if (name === "key") continue;
        const attribute = name.replace(/^(stroke|fill|clip)([A-Z].*)$/, (_, prefix, suffix) => `${prefix}-${suffix.toLowerCase()}`);
        shape.setAttribute(attribute, String(value));
      }
      return shape;
    })}
  </svg>;
}
