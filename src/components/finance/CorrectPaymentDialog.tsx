import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { PencilLine } from "lucide-react";
import { useToast } from "@/hooks/use-toast";
import { mapPaymentCorrectionError } from "@/lib/payment-correction";

const fmt = (n: number) => n.toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });

/** Corrects the amount of a customer receipt that was recorded wrongly (e.g. the invoice total instead of what was paid). */
export function CorrectPaymentDialog({ payment, onClose }: { payment: any; onClose: () => void }) {
  const { toast } = useToast();
  const qc = useQueryClient();
  const recorded = Number(payment.amount);
  const invoiceTotal = payment.invoices?.total_amount != null ? Number(payment.invoices.total_amount) : null;
  const cur = payment.invoices?.currency ?? payment.currency ?? "";
  const [amount, setAmount] = useState("");
  const [reference, setReference] = useState(payment.reference_number ?? "");
  const [reason, setReason] = useState("");

  const value = parseFloat(amount);
  const valid = value > 0 && Math.abs(value - recorded) >= 0.005 && reason.trim().length > 0;
  const diff = value > 0 ? value - recorded : 0;

  const save = useMutation({
    mutationFn: async () => {
      const { data, error } = await (supabase as any).rpc("correct_customer_payment", {
        _payment_id: payment.id, _correct_amount: value, _reason: reason.trim(), _reference: reference.trim() || null,
      });
      if (error) throw error;
      return data;
    },
    onSuccess: () => {
      for (const k of ["payments", "payments-summary", "unpaid-invoices", "invoices", "unrecorded-payments", "finance-dashboard-metrics"])
        qc.invalidateQueries({ queryKey: [k] });
      toast({ title: "Payment corrected", description: `${payment.payment_number}: ${cur} ${fmt(recorded)} → ${cur} ${fmt(value)}` });
      onClose();
    },
    onError: (e: any) => toast({ title: "Could not correct the payment", description: mapPaymentCorrectionError(e), variant: "destructive" }),
  });

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle className="flex items-center gap-2"><PencilLine className="h-4 w-4" />Correct {payment.payment_number}</DialogTitle>
        </DialogHeader>
        <div className="space-y-4">
          <div className="rounded bg-muted/40 p-3 text-sm space-y-1">
            <div className="flex justify-between"><span className="text-muted-foreground">Invoice</span><span className="font-mono">{payment.invoices?.invoice_number ?? "—"}</span></div>
            <div className="flex justify-between"><span className="text-muted-foreground">Customer</span><span>{payment.invoices?.customer_name ?? "—"}</span></div>
            {invoiceTotal != null && (
              <div className="flex justify-between"><span className="text-muted-foreground">Invoice total</span><span className="font-mono">{cur} {fmt(invoiceTotal)}</span></div>
            )}
            <div className="flex justify-between font-medium"><span>Recorded as received</span><span className="font-mono">{cur} {fmt(recorded)}</span></div>
          </div>
          <div className="grid grid-cols-2 gap-3">
            <div className="space-y-2">
              <Label>Amount actually received *</Label>
              <Input type="number" step="0.01" min="0" value={amount} onChange={(e) => setAmount(e.target.value)} autoFocus />
            </div>
            <div className="space-y-2">
              <Label>Reference #</Label>
              <Input value={reference} onChange={(e) => setReference(e.target.value)} placeholder="Bank / transaction ID" />
            </div>
          </div>
          <div className="space-y-2">
            <Label>Reason *</Label>
            <Textarea value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. Client paid 400,000; the invoice total was entered by mistake" className="h-16" />
          </div>
          {value > 0 && Math.abs(diff) >= 0.005 && (
            <p className="text-sm text-muted-foreground">
              The bank account and the customer's balance move by {cur} {fmt(Math.abs(diff))} ({diff < 0 ? "less received" : "more received"}).
              {invoiceTotal != null && value < invoiceTotal ? <> The invoice goes back to unpaid with {cur} {fmt(invoiceTotal - value)} outstanding.</> : null}
              {" "}The original amount, who corrected it and why stay on the payment.
            </p>
          )}
        </div>
        <DialogFooter>
          <Button variant="outline" onClick={onClose}>Cancel</Button>
          <Button onClick={() => save.mutate()} disabled={!valid || save.isPending}>Correct payment</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
