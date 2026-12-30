/** Turns database errors from correct_customer_payment into plain messages. */
export function mapPaymentCorrectionError(e: { message?: string } | null | undefined): string {
  const m = e?.message ?? "";
  if (m.includes("payment_reconciled")) return "This payment is already ticked off in a bank reconciliation. Undo that reconciliation line first, then correct it.";
  if (m.includes("overpayment_not_allowed")) return "That amount is more than the invoice still allows. Check the amount, or credit the invoice difference first.";
  if (m.includes("period") && m.includes("closed")) return "The month of this payment is closed. Reopen the period, or ask the accountant to post an adjustment.";
  if (m.includes("42501") || m.toLowerCase().includes("only an admin or accountant")) return "Only an admin or accountant can correct a payment.";
  return m.replace(/^.*?ERROR:\s*/, "") || "Something went wrong";
}
