// Downtown layouts for CITY's FIT: every bays x storeys combination the phone may need, placed by
// Skyewriter's own code, written as one JSON file the studio serves next to the skins.
//
//   dotnet run --project tools/layouts -- [out.json]        (default field-tests/fit/skins/layouts.json)
//
// For each layout: Skyhook.Core DowntownLayout.Build (the default fourplex seed, repeated across bays)
// gives the boxes, and BlockPlacement.ForBox gives each box's Revit placement (feet -> metres here):
// host = origin + Rz(rotationDeg) p, the frame of skyhook-skyewriter fourplex-placements.json. The
// phone applies it to the skins (tools/skins_to_usdz.py) in Y up as (x, z, -y) + Ry(rotationDeg) p.
//
// Choices made in artoronto, not in Skyewriter (David, 2026-11-29):
//  - Full floors: Skyewriter leaves a single leftover floor empty (an odd storey count); its empty
//    cells are still boxes, so here they get the skin of their floor (basement, ground, upper).
//  - Porches: Skyewriter spawns a street and a rear porch per bay pair; the porch TYPE (01-09) is
//    left to the phone, since every type uses the same placement.
//  - Townhouse ends: none yet. Bays repeat mirrored, as Skyewriter's seed does.
//  - Two foundations: "basement" (Skyewriter's default: half-sunk basement, GF at 1.5 m, porches) and
//    "grade" (David: "units can start at grade +6in for snow": Basement = false, GF 0.5 ft). Skyewriter
//    spawns porches only with the basement and the 1.5 m GF, so the grade layouts have none. A B module
//    standing above grade uses the uncut skin (DT_MOD-B-uncut); the basement one is cut at grade.
//  - Later (David): taller buildings need a separate stair module, two exit stairs on the side.
using System.Text.Json;
using Skyhook.Skyewriter;

const double M = 0.3048;
string outPath = args.Length > 0 ? args[0] : Path.Combine("field-tests", "fit", "skins", "layouts.json");

string SkinFor(BoxData bd, bool empty)
{
    // Skyewriter's rule (SkywriterDialog.Skin.cs): LinkView_ + the module name's 2nd letter.
    string name = bd.Type?.Name ?? "";
    char c = !empty && name.Length > 1 ? char.ToUpperInvariant(name[1]) : '?';
    if (c is 'B' or 'G' or 'S') return "DT_MOD-" + c + (c == 'B' && bd.Z > -0.01 ? "-uncut" : "");
    // Full floors: an empty cell takes its floor's skin (floor 1 is the basement).
    return bd.Floor <= 1 ? (bd.Z > -0.01 ? "DT_MOD-B-uncut" : "DT_MOD-B") : bd.Floor == 2 ? "DT_MOD-G" : "DT_MOD-S";
}

var layouts = new List<object>();
foreach (string foundation in new[] { "basement", "grade" })
for (int storeys = 1; storeys <= 4; storeys++)
for (int bays = 1; bays <= 12; bays++)
{
    var r = DowntownLayout.Build(foundation == "basement"
        ? new DowntownRequest { Bays = bays, Storeys = storeys }
        : new DowntownRequest { Bays = bays, Storeys = storeys, Basement = false, GroundFloorHeight = "0.5'" });
    var line = ProductLine.Active;
    var blocks = new List<object>();
    int filled = 0;
    foreach (var bd in r.Boxes)
    {
        var p = BlockPlacement.ForBox(bd, line);
        string type = bd.Type?.Name ?? "";
        bool porch = type.Equals("DT_PCH", StringComparison.OrdinalIgnoreCase);
        bool empty = !porch && bd.Side == RowSide.Corridor && bd.Tag == 0;
        if (empty) filled++;
        double rot = ((p.RotationDeg % 360) + 360) % 360;
        blocks.Add(new
        {
            skin = porch ? "DT_PCH" : SkinFor(bd, empty),
            porch = porch ? (Math.Abs(rot - 180) < 0.01 ? "street" : "rear") : null,
            type,
            filled = empty,
            bay = bd.Bay,
            floor = bd.Floor,
            originM = new[] { Math.Round(p.X * M, 4), Math.Round(p.Y * M, 4), Math.Round(p.Z * M, 4) },
            rotationDeg = Math.Round(rot, 3),
        });
    }
    layouts.Add(new
    {
        foundation, bays, storeys, basement = r.Basement,
        units = r.Units, filledCells = filled, rejected = r.Rejected,
        widthM = Math.Round(r.FootprintWidthFt * M, 3),
        lengthM = Math.Round(r.FootprintLengthFt * M, 3),
        topM = Math.Round(r.TopFt * M, 3),
        blocks,
    });
}

var doc = new
{
    note = "Downtown layouts by Skyewriter's Skyhook.Core (DowntownLayout.Build + BlockPlacement.ForBox), " +
           "Revit frame in metres (x east, y north, z up; grade 0; the building's top-left corner at the origin, " +
           "street porch on +y). host = originM + Rz(rotationDeg) * skin point. Made by artoronto tools/layouts.",
    madeUtc = DateTime.UtcNow.ToString("u"),
    layouts,
};
Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(outPath))!);
File.WriteAllText(outPath, JsonSerializer.Serialize(doc, new JsonSerializerOptions
{
    WriteIndented = false,
    DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull,
}));
Console.WriteLine($"{layouts.Count} layouts -> {Path.GetFullPath(outPath)}");
