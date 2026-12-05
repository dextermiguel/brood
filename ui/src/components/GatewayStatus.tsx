import { cva, type VariantProps } from "class-variance-authority";
import type { HTMLAttributes } from "react";

import { cn } from "@/lib/utils";

const statusVariants = cva("flex items-center gap-2 text-sm", {
  variants: {
    state: {
      connecting: "text-muted-foreground",
      connected: "text-emerald-600 dark:text-emerald-300",
      unavailable: "text-red-600 dark:text-red-300",
    },
  },
  defaultVariants: {
    state: "connecting",
  },
});

type GatewayStatusProps = HTMLAttributes<HTMLParagraphElement> &
  VariantProps<typeof statusVariants>;

export function GatewayStatus({ className, state, children, ...props }: GatewayStatusProps) {
  return (
    <p role="status" className={cn(statusVariants({ state }), className)} {...props}>
      <span
        aria-hidden="true"
        className={cn("size-2 rounded-full bg-current", state === "connecting" && "animate-pulse")}
      />
      {children}
    </p>
  );
}
