import { describe, it, expect } from "vitest";
import { mapPaymentCorrectionError } from "../payment-correction";

describe("payment correction errors", () => {
  it("explains a reconciled payment", () => {
    expect(mapPaymentCorrectionError({ message: "payment_reconciled: PAY-1 is cleared" })).toMatch(/bank reconciliation/);
  });
  it("explains overpayment", () => {
    expect(mapPaymentCorrectionError({ message: "overpayment_not_allowed: invoice total 5" })).toMatch(/more than the invoice/);
  });
  it("passes other messages through", () => {
    expect(mapPaymentCorrectionError({ message: "Say why the payment is being corrected" })).toBe("Say why the payment is being corrected");
    expect(mapPaymentCorrectionError(null)).toBe("Something went wrong");
  });
});
