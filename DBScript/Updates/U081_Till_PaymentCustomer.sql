/* =============================================================================
   U081_Till_PaymentCustomer.sql   (2026-12-01)
   Update for a till db (z_pos_fnt_db) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again. One new NULL column; old bills are not changed. Needs U077.

   The customer picked for a bank transfer / cheque is kept by CustomerId, beside the slip / cheque number:
     - zf_tb_InvoicePayment + CustomerId (back office z_tb_Customer). TillService sets it in the same transaction as
       the bill; zf_sp_SaveInvoice is not changed.
     - zf_sp_GetInvoicesByNo: also CustomerId (sent up with the bill)
   Same change in the full script: 02_FrontCashier_zf.sql.

   Order: U081_BackOffice_PaymentCustomer.sql + the new ItemApi first, then on each till:
     1. sqlcmd -S .\SQLEXPRESS -d z_pos_fnt_db -E -I -b -i U081_Till_PaymentCustomer.sql
     2. install the new TillService and the new billing page (the old ones keep working after the script)
   Without it the billing page shows no customers to pick.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID(N'dbo.zf_tb_InvoicePayment', 'U') IS NULL OR COL_LENGTH('dbo.zf_tb_Invoice', 'BackDatedAt') IS NULL
BEGIN
    RAISERROR('This is not a till database, or U077_Till_BackDatedBill.sql was not run - run it first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO
IF COL_LENGTH('dbo.zf_tb_InvoicePayment', 'CustomerId') IS NULL
    ALTER TABLE dbo.zf_tb_InvoicePayment ADD CustomerId INT NULL;
GO
IF OBJECT_ID(N'dbo.zf_sp_GetInvoicesByNo', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetInvoicesByNo;
GO
CREATE PROCEDURE dbo.zf_sp_GetInvoicesByNo
    @InvoiceNos dbo.zf_tt_InvoiceNo READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SELECT i.InvoiceNo, i.InvoiceSeq, i.ZNo, i.InvType, i.InvDate, i.CashierId, i.GrossAmount, i.Discount, i.NetAmount, i.Status, i.PriceType,
           i.BackDatedAt, i.BackDateReason   -- back dated bill (U077), NULL = normal
    FROM dbo.zf_tb_Invoice i JOIN @InvoiceNos n ON n.InvoiceNo = i.InvoiceNo ORDER BY i.InvoiceSeq;

    SELECT it.InvoiceNo, it.LineNum, it.ItemId, it.Qty, it.UnitPrice, it.Discount, it.Amount, it.LineDescrip, it.PriceType,
           it.UnitCost   -- back office sales dashboard profit
    FROM dbo.zf_tb_InvoiceItem it JOIN @InvoiceNos n ON n.InvoiceNo = it.InvoiceNo;

    SELECT p.InvoiceNo, p.LineNum, p.PayType, p.Amount, p.RefNo,
           p.CustomerId   -- bank transfer / cheque: the customer picked (U081), NULL = none
    FROM dbo.zf_tb_InvoicePayment p JOIN @InvoiceNos n ON n.InvoiceNo = p.InvoiceNo;
END
GO
SET NOEXEC OFF;
GO
PRINT 'U081_Till_PaymentCustomer done: zf_tb_InvoicePayment.CustomerId, zf_sp_GetInvoicesByNo.';
GO
