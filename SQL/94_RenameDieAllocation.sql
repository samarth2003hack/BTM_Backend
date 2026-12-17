/* ---------------------------------------------------------------------------
   94_RenameDieAllocation.sql
   The Die Master page is now called "Die Allocation": a die is a Part Master
   part, and this page allocates it to the forged part and grade it makes and
   tracks its life. Only the menu name changes (page, API and table keep their
   names). Safe to run more than once.
   --------------------------------------------------------------------------- */
UPDATE dbo.Menulist
   SET ModuleName = 'Die Allocation'
 WHERE ModulePage = 'Modules/Masters/DieMaster.html'
   AND ModuleName <> 'Die Allocation';
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' menu row(s) renamed to Die Allocation.';
GO

PRINT '94_RenameDieAllocation.sql done.';
GO
