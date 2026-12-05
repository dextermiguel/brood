import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { GatewayStatusBar } from "@/GatewayStatusBar";

describe("GatewayStatusBar", () => {
  it("shows the Gateway label and opens details on hover", () => {
    render(<GatewayStatusBar connected streamReady />);

    expect(screen.getByText("Gateway")).toBeInTheDocument();
    const status = screen.getByRole("button", { name: "Gateway status" });
    fireEvent.mouseEnter(status);

    expect(screen.getByRole("dialog", { name: "Gateway status details" })).toBeInTheDocument();
  });

  it("shows the gateway as offline when the socket is disconnected", () => {
    render(<GatewayStatusBar connected={false} streamReady={false} />);

    expect(screen.getByText("Gateway offline")).toBeInTheDocument();
  });

  it("shows stream state from props", () => {
    const { rerender } = render(<GatewayStatusBar connected streamReady />);

    expect(screen.getByLabelText("Stream connected")).toBeInTheDocument();
    expect(screen.getByText("Stream")).toBeInTheDocument();

    rerender(<GatewayStatusBar connected streamReady={false} />);

    expect(screen.getByLabelText("Stream disconnected")).toBeInTheDocument();
    expect(screen.getByText("Stream connecting")).toBeInTheDocument();
  });

  it("does not render an MCP indicator", () => {
    render(<GatewayStatusBar connected streamReady />);

    expect(screen.queryByLabelText("MCP servers status")).not.toBeInTheDocument();
    expect(screen.queryByText(/MCP/)).not.toBeInTheDocument();
  });
});
