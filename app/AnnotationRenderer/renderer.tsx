import React from "react";
import { createRoot } from "react-dom/client";
import { defineCatalog, type Spec } from "@json-render/core";
import { defineRegistry, JSONUIProvider, Renderer } from "@json-render/react";
import { schema } from "@json-render/react/schema";
import { z } from "zod";

const circle = z.object({
  x: z.number(),
  y: z.number(),
  width: z.number().positive(),
  height: z.number().positive(),
  color: z.string().regex(/^#[0-9a-f]{6}$/i),
  stroke: z.number().positive().max(4),
  variation: z.number().min(0).max(1),
});

const placement = {
  x: z.number(), y: z.number(), width: z.number().positive(), text: z.string(),
};
const label = z.object({
  ...placement, fromX: z.number(), fromY: z.number(), targetX: z.number(), targetY: z.number(),
  color: z.string().regex(/^#[0-9a-f]{6}$/i),
});
const connector = circle.pick({ color: true, stroke: true, variation: true }).extend({
  fromX: z.number(), fromY: z.number(), targetX: z.number(), targetY: z.number(), arrow: z.boolean(),
});
const reply = z.object({ ...placement, height: z.number().nonnegative(), below: z.boolean() });

const catalog = defineCatalog(schema, {
  actions: {},
  components: {
    Overlay: { props: z.object({}), slots: ["default"] },
    Circle: { props: circle },
    Connector: { props: connector },
    Label: { props: label },
    Reply: { props: reply },
  },
});

// Stable geometry keeps a mark from changing shape as its frame updates.
function ringPath(x: number, y: number, width: number, height: number, variation: number): string {
  const rx = width / 2 + 5;
  const ry = height / 2 + 5;
  const cx = x + width / 2;
  const cy = y + height / 2;
  const wobble = Math.min(3, rx * 0.09, ry * 0.09);
  const phase = variation * 2 * Math.PI;
  const points = Array.from({ length: 16 }, (_, i) => {
    const t = i * Math.PI / 8 + phase;
    const drift = wobble * (0.65 * Math.sin(3 * t + phase) + 0.35 * Math.cos(5 * t - phase));
    return [cx + (rx + drift) * Math.cos(t), cy + (ry + drift) * Math.sin(t)] as const;
  });
  const last = points[points.length - 1];
  let from = last;
  const segments = points.map(point => {
    const midpoint = [(from[0] + point[0]) / 2, (from[1] + point[1]) / 2];
    const curve = `Q ${from[0]} ${from[1]} ${midpoint[0]} ${midpoint[1]}`;
    from = point;
    return curve;
  });
  const previous = points[points.length - 2];
  return `M ${(previous[0] + last[0]) / 2} ${(previous[1] + last[1]) / 2} ${segments.join(" ")} Z`;
}

function connectorPath(fromX: number, fromY: number, toX: number, toY: number, arrow: boolean, curve: number): string {
  const dx = toX - fromX;
  const dy = toY - fromY;
  const length = Math.hypot(dx, dy);
  if (length < 4) return "";
  const bend = Math.min(18, length * 0.14) * curve;
  const cx = (fromX + toX) / 2 - dy * bend / length;
  const cy = (fromY + toY) / 2 + dx * bend / length;
  const shaft = `M ${fromX} ${fromY} Q ${cx} ${cy} ${toX} ${toY}`;
  if (!arrow) return shaft;
  const heading = Math.atan2(toY - cy, toX - cx);
  const tip = Math.min(10, length * 0.3);
  const wingA = [toX - tip * Math.cos(heading + 0.48), toY - tip * Math.sin(heading + 0.48)];
  const wingB = [toX - tip * Math.cos(heading - 0.48), toY - tip * Math.sin(heading - 0.48)];
  return `${shaft} M ${wingA[0]} ${wingA[1]} L ${toX} ${toY} L ${wingB[0]} ${wingB[1]}`;
}

function InkStroke({ path, color, width, draws = false }: { path: string; color: string; width: number; draws?: boolean }) {
  return <svg className={draws ? "ink ink-ring" : "ink"} aria-hidden="true" fill="none" strokeLinecap="round" strokeLinejoin="round">
    <path d={path} pathLength={1} stroke="#12151a" strokeWidth={width + 2} />
    <path d={path} pathLength={1} stroke={color} strokeWidth={width} />
  </svg>;
}

const { registry } = defineRegistry(catalog, {
  actions: {},
  components: {
    Overlay: ({ children }) => <>{children}</>,
    Circle: ({ props }) => {
      const parsed = circle.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, height, color, stroke, variation } = parsed.data;
      return <InkStroke path={ringPath(x, y, width, height, variation)} color={color} width={Math.min(stroke + 0.5, 4)} draws />;
    },
    Connector: ({ props }) => {
      const parsed = connector.safeParse(props);
      if (!parsed.success) return null;
      const { fromX, fromY, targetX, targetY, arrow, color, stroke, variation } = parsed.data;
      const curve = variation < 0.5 ? -0.45 - variation : 0.45 + variation - 0.5;
      return <InkStroke path={connectorPath(fromX, fromY, targetX, targetY, arrow, curve)} color={color} width={stroke} draws />;
    },
    Label: ({ props }) => {
      const parsed = label.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, text, fromX, fromY, targetX, targetY, color } = parsed.data;
      return <>
        <InkStroke path={connectorPath(fromX, fromY, targetX, targetY, true, 0.5)} color={color} width={1.5} />
        <div className="label" style={{ left: x, top: y, width }}>
          <span>{text}</span>
        </div>
      </>;
    },
    Reply: ({ props }) => {
      const parsed = reply.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, height, below, text } = parsed.data;
      return <div className="reply-area" style={{ left: x, top: y, width, height, justifyContent: below ? "start" : "end" }}>
        <div className="reply"><span>{text}</span></div>
      </div>;
    },
  },
});

declare global {
  interface Window { renderAnnotations(spec: Spec): void }
}

const mount = document.getElementById("annotations");
if (!mount) throw new Error("OpenSky annotations container missing");
const root = createRoot(mount);
window.renderAnnotations = (spec: Spec) => {
  root.render(
    <JSONUIProvider registry={registry}>
      <Renderer registry={registry} spec={spec} />
    </JSONUIProvider>,
  );
};
