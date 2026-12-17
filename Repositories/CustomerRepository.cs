using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Repositories
{
    // Simple customer list for quotations and invoices (z_tb_Customer). Delete = Status 0, so old documents keep
    // their customer link; documents also carry their own copy of the name / address / phone.
    public class CustomerRepository : ICustomerRepository
    {
        private readonly AppDbContext _context;

        public CustomerRepository(AppDbContext context)
        {
            _context = context;
        }

        public async Task<List<Customer>> SearchAsync(string? text, int top)
        {
            var q = _context.Customers.AsNoTracking().Where(c => c.Status == 1);
            var t = (text ?? "").Trim();
            if (t.Length > 0)
                q = q.Where(c => c.Name.Contains(t) || (c.Phone != null && c.Phone.Contains(t))
                                 || (c.ShortName != null && c.ShortName.Contains(t)));
            return await q.OrderBy(c => c.Name).Take(top).ToListAsync();
        }

        // the active customers with a short name, for the till to pick from. null = a db without U081: nothing may be
        // picked, the CustomerId could not be kept.
        public async Task<List<CustomerShortName>?> GetShortNamesAsync()
        {
            var ready = await _context.Database.SqlQueryRaw<int>(
                "SELECT CASE WHEN COL_LENGTH('dbo.z_tb_SalesPayment', 'CustomerId') IS NULL THEN 0 ELSE 1 END AS Value").ToListAsync();
            if (ready.FirstOrDefault() != 1)
                return null;
            return await _context.Customers.AsNoTracking()
                .Where(c => c.Status == 1 && c.ShortName != null && c.ShortName != "")
                .OrderBy(c => c.Name)
                .Select(c => new CustomerShortName { CustomerId = c.CustomerId, ShortName = c.ShortName!, Name = c.Name })
                .ToListAsync();
        }

        public async Task<Customer?> GetByIdAsync(int customerId)
        {
            return await _context.Customers.AsNoTracking()
                .FirstOrDefaultAsync(c => c.CustomerId == customerId && c.Status == 1);
        }

        public async Task<Customer> AddAsync(Customer customer)
        {
            Clean(customer);
            await CheckAsync(customer, 0);
            customer.CustomerId = 0;
            customer.Status = 1;
            customer.CDate = customer.UDate = DateTime.Now;
            _context.Customers.Add(customer);
            await _context.SaveChangesAsync();
            return customer;
        }

        public async Task<Customer> UpdateAsync(int customerId, Customer customer)
        {
            var row = await _context.Customers.FirstOrDefaultAsync(c => c.CustomerId == customerId && c.Status == 1)
                      ?? throw new KeyNotFoundException();
            Clean(customer);
            await CheckAsync(customer, customerId);
            row.Name = customer.Name;
            row.Address = customer.Address;
            row.Phone = customer.Phone;
            row.Email = customer.Email;
            row.ShortName = customer.ShortName;
            row.WaBills = customer.WaBills;
            row.AutoReceive = customer.AutoReceive;
            row.UserId = customer.UserId;
            row.UDate = DateTime.Now;
            await _context.SaveChangesAsync();
            return row;
        }

        public async Task DeleteAsync(int customerId, int? userId)
        {
            var row = await _context.Customers.FirstOrDefaultAsync(c => c.CustomerId == customerId && c.Status == 1)
                      ?? throw new KeyNotFoundException();
            row.Status = 0;
            row.UserId = userId;
            row.UDate = DateTime.Now;
            await _context.SaveChangesAsync();
        }

        private static void Clean(Customer c)
        {
            c.Name = (c.Name ?? "").Trim();
            c.Address = Blank(c.Address);
            c.Phone = Blank(c.Phone);
            c.Email = Blank(c.Email);
            // "hq , Head office," -> "HQ, HEAD OFFICE" (the till's reference is matched ignoring case and spaces around)
            var names = ShortNames(c.ShortName);
            c.ShortName = names.Count == 0 ? null : string.Join(", ", names);
        }

        // the short names of a customer, upper case, no blanks / repeats
        public static List<string> ShortNames(string? s) =>
            (s ?? "").Split(',').Select(x => x.Trim().ToUpperInvariant()).Where(x => x.Length > 0).Distinct().ToList();

        private async Task CheckAsync(Customer c, int customerId)
        {
            if (c.Name.Length == 0) throw new SalesDocException("Customer name is required.");
            if (c.Name.Length > 100) throw new SalesDocException("Customer name: max 100 characters.");
            if (c.Address?.Length > 200) throw new SalesDocException("Address: max 200 characters.");
            if (c.Phone?.Length > 20) throw new SalesDocException("Phone: max 20 characters.");
            if (c.Email?.Length > 100) throw new SalesDocException("Email: max 100 characters.");
            if (c.Email != null && !c.Email.Contains('@')) throw new SalesDocException("Email is not valid.");
            if (await _context.Customers.AnyAsync(x => x.Status == 1 && x.CustomerId != customerId && x.Name == c.Name))
                throw new SalesDocException($"A customer named '{c.Name}' already exists.");
            if (c.ShortName?.Length > 100) throw new SalesDocException("Short name: max 100 characters.");
            if (c.WaBills && c.Phone == null) throw new SalesDocException("Auto send WhatsApp bills needs a phone number.");
            var mine = ShortNames(c.ShortName);
            if (mine.Count > 0)
            {
                // a short name belongs to one customer only (else a bill would match two)
                var others = await _context.Customers.AsNoTracking()
                    .Where(x => x.Status == 1 && x.CustomerId != customerId && x.ShortName != null)
                    .Select(x => new { x.Name, x.ShortName }).ToListAsync();
                foreach (var o in others)
                {
                    var same = ShortNames(o.ShortName).Intersect(mine).FirstOrDefault();
                    if (same != null) throw new SalesDocException($"Short name '{same}' is already used by {o.Name}.");
                }
            }
        }

        private static string? Blank(string? s) => string.IsNullOrWhiteSpace(s) ? null : s.Trim();
    }
}
