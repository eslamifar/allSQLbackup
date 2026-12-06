using System.Security.Cryptography;
using System.Text;

namespace AllSqlBackup.Web;

public sealed class ControlKey
{
    private readonly byte[] _expected;

    public ControlKey(string directory)
    {
        var path = Path.Combine(directory, "control.token");
        if (!File.Exists(path))
        {
            using var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            using var writer = new StreamWriter(file);
            writer.Write(Convert.ToHexString(RandomNumberGenerator.GetBytes(32)));
        }

        var key = File.ReadAllText(path).Trim();
        if (key.Length != 64 || !key.All(Uri.IsHexDigit)) throw new InvalidDataException("Invalid control.token.");
        _expected = Encoding.ASCII.GetBytes(key);
    }

    public bool Matches(string? supplied) => supplied is { Length: 64 } && supplied.All(Uri.IsHexDigit)
        && CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(supplied), _expected);
}
