/* =============================================================================
   U083_BackOffice_CashMovesReport.sql   (2026-12-03)
   Update for a back office db (easyway) that is ALREADY deployed; the same as the full script
   54_BackOffice_CashMovesReport.sql - change both together.
   SQL Server 2008 R2 and newer. Safe to run again. No table, column or data change (one read-only procedure).
     sqlcmd -S <server> -d easyway -E -I -b -i U083_BackOffice_CashMovesReport.sql
   Then: the new ItemApi (api/Report/CashMoves) and the back office UI of 2026-12-03. The old ItemApi keeps working.

   Back office > Reports > Paid in / Paid out:
     z_sp_RptCashMoves   every opening cash / paid in / paid out of the tills (z_tb_CashMovement, U018) from
                         @FromDate to @ToDate (both included), newest first, with the till, Z, cashier, reason and -
                         for a paid out that paid a supplier's till payment request (U032) - the supplier, the request
                         and the PAYMENT reference it made in the supplier ledger.
                         @ByBusinessDate 0: by the till time of the row; 1: by the business day of the row's Z, as
                         Day Reports (U056 / U058): a balanced Z its BusinessDate, a Z not balanced yet the day of
                         its last bill / cash movement (06:00 to 06:00) - so the totals match Day Reports.
                         Replaced opening cash (Status 9) is in the list too; the page hides it unless asked.
                         All other filters (type, till, cashier, reason, supplier, amount) are on the page.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID(N'dbo.z_tb_CashMovement', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_ZReport', 'U') IS NULL
   OR OBJECT_ID(N'dbo.z_tb_TillPayRequest', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_TillPayReceipt', 'U') IS NULL
   OR OBJECT_ID(N'dbo.z_tb_SupplierLedger', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_SalesInvoice', 'U') IS NULL
BEGIN
    RAISERROR('Cash movements / Z reports / till payments are not in this database (run U018 and U032 first) - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

IF OBJECT_ID('dbo.z_sp_RptCashMoves', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_RptCashMoves;
GO

-- Every opening cash (Kind 1) / paid in (2) / paid out (3) from @FromDate to @ToDate (both included), newest first.
-- Status 1 active, 9 replaced opening cash (typed again before the Z's first bill).
CREATE PROCEDURE dbo.z_sp_RptCashMoves
    @FromDate DATE, @ToDate DATE, @LocationId INT = 1, @ByBusinessDate BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @From DATETIME, @To DATETIME;
    SET @From = @FromDate;
    SET @To = DATEADD(DAY, 1, CAST(@ToDate AS DATETIME));

    -- Zs not balanced yet (no z_tb_ZReport row): dated as Day Reports (z_fn_DayZs, U058) - the day of the last bill /
    -- cash movement, the day running 06:00 to 06:00
    DECLARE @Open TABLE (TerminalId INT NOT NULL, ZNo INT NOT NULL, LastAt DATETIME NOT NULL, PRIMARY KEY (TerminalId, ZNo));
    INSERT @Open (TerminalId, ZNo, LastAt)
    SELECT m.TerminalId, m.ZNo, MAX(m.CreatedAt)
    FROM dbo.z_tb_CashMovement m
    WHERE m.LocationId = @LocationId
      AND NOT EXISTS (SELECT 1 FROM dbo.z_tb_ZReport z WHERE z.TerminalId = m.TerminalId AND z.ZNo = m.ZNo)
    GROUP BY m.TerminalId, m.ZNo;

    IF EXISTS (SELECT 1 FROM @Open)
        UPDATE o SET LastAt = b.LastBill
        FROM @Open o
        JOIN (SELECT s.TerminalId, s.ZNo, MAX(s.InvDate) AS LastBill
              FROM dbo.z_tb_SalesInvoice s
              JOIN @Open p ON p.TerminalId = s.TerminalId AND p.ZNo = s.ZNo
              GROUP BY s.TerminalId, s.ZNo) b ON b.TerminalId = o.TerminalId AND b.ZNo = o.ZNo
        WHERE b.LastBill > o.LastAt;

    SELECT x.TerminalId, x.TerminalCode, x.TerminalName, x.ZNo, x.MoveId, x.Kind, x.Amount, x.Reason, x.CashierId,
           x.CashierName, x.CreatedAt, x.BusinessDate, x.ZClosed, x.Status, x.RequestId, x.SuppId, x.SuppName, x.PaymentRef
    FROM (
        SELECT m.TerminalId, CAST(t.TerminalCode AS NVARCHAR(50)) AS TerminalCode,
               CAST(t.TerminalName AS NVARCHAR(100)) AS TerminalName, m.ZNo, m.MoveId, m.Kind,
               CAST(m.Amount AS DECIMAL(18,2)) AS Amount, m.Reason, m.CashierId,
               CAST(u.UserName AS NVARCHAR(100)) AS CashierName, m.CreatedAt,
               CAST(CASE WHEN z.ZNo IS NOT NULL THEN CAST(z.BusinessDate AS DATETIME)
                         ELSE DATEADD(HOUR, -6, ISNULL(o.LastAt, m.CreatedAt)) END AS DATE) AS BusinessDate,
               CAST(CASE WHEN z.ZNo IS NULL THEN 0 ELSE 1 END AS BIT) AS ZClosed,
               m.Status, rq.RequestId, r.SuppId, CAST(su.SuppName AS NVARCHAR(200)) AS SuppName,
               CAST(l.ReferenceId AS NVARCHAR(100)) AS PaymentRef
        FROM dbo.z_tb_CashMovement m
        LEFT JOIN dbo.z_tb_Terminal t ON t.TerminalId = m.TerminalId
        LEFT JOIN dbo.z_tb_User u ON u.LoginName = m.CashierId
        LEFT JOIN dbo.z_tb_ZReport z ON z.TerminalId = m.TerminalId AND z.ZNo = m.ZNo
        LEFT JOIN @Open o ON o.TerminalId = m.TerminalId AND o.ZNo = m.ZNo
        -- the till payment request a paid out paid: the receipt of that paid out, else the request it marked paid
        OUTER APPLY (SELECT TOP 1 p.RequestId, p.PaymentLedgerId
                     FROM (SELECT pr.RequestId, pr.PaymentLedgerId, 1 AS Pick
                           FROM dbo.z_tb_TillPayReceipt pr
                           WHERE pr.TerminalId = m.TerminalId AND pr.MoveId = m.MoveId
                           UNION ALL
                           SELECT q.RequestId, q.PaymentLedgerId, 2
                           FROM dbo.z_tb_TillPayRequest q
                           WHERE q.PaidTerminalId = m.TerminalId AND q.PaidMoveId = m.MoveId) p
                     WHERE m.Kind = 3
                     ORDER BY p.Pick) rq
        LEFT JOIN dbo.z_tb_TillPayRequest r ON r.RequestId = rq.RequestId
        LEFT JOIN dbo.z_tb_Supplier su ON su.SuppId = r.SuppId
        LEFT JOIN dbo.z_tb_SupplierLedger l ON l.LedgerId = rq.PaymentLedgerId
        WHERE m.LocationId = @LocationId
    ) x
    WHERE (@ByBusinessDate = 0 AND x.CreatedAt >= @From AND x.CreatedAt < @To)
       OR (@ByBusinessDate = 1 AND x.BusinessDate >= @FromDate AND x.BusinessDate <= @ToDate)
    ORDER BY x.CreatedAt DESC, x.TerminalId, x.MoveId DESC
    OPTION (RECOMPILE);
END
GO

SET NOEXEC OFF;
GO
PRINT 'U083 done: z_sp_RptCashMoves (Reports > Paid in / Paid out).';
GO
