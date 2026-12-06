import os
import shutil
import re
import time
from watchdog.events import FileSystemEventHandler
from database import DatabaseOperations

class FileHandler(FileSystemEventHandler):
    def __init__(self, source_dir, success_dir, failed_dir, processed_files=None):
        # Fájlok elérési mappája
        self.source_dir = source_dir
        # Sikeresen felismert rendszámok mappája
        self.success_dir = success_dir
        # Sikertelenül felismert rendszámok mappája
        self.failed_dir = failed_dir
        # Sikeresen feldolgozott fájlok
        self.processed_files = processed_files if processed_files is not None else set()
        # Az utolsó feldolgozás idejének tárolása
        self.last_processed_time = {}

    def on_created(self, event):
        if event.is_directory:
            return
        
        time.sleep(2)  # Kis várakozás, hogy a fájl teljesen felmásolódjon

        filepath = event.src_path
        filename = os.path.basename(filepath)

        # Ellenőrizzük, hogy a fájl már feldolgozásra került-e az elmúlt 5 másodpercben
        current_time = time.time()
        if filename in self.last_processed_time:
            elapsed_time = current_time - self.last_processed_time[filename]
            if elapsed_time < 5:  # 5 másodperces korlát az újabb feldolgozás előtt
                print(f"A fájl már feldolgozásra került: {filename}")
                return

        # Rendszám regex
        match = re.search(r'(?:porta_ki_|teher_be_|porta_be_)([A-Z0-9]+)', filename)

        try:
            if match:
                plate_number = match.group(1)
                print(f"A rendszám felismerve: {plate_number}")
                result = DatabaseOperations().Databasevalidate(plate_number)

                if result:
                    shutil.move(filepath, os.path.join(self.success_dir, filename))
                    print(f"A fájl áthelyezve a success mappába: {filename}")
                else:
                    shutil.move(filepath, os.path.join(self.failed_dir, filename))
                    print(f"A fájl áthelyezve a failed mappába: {filename}")
            else:
                print("Nem sikerült felismerni a rendszámot.")
                shutil.move(filepath, os.path.join(self.failed_dir, filename))

            # A fájl hozzáadása a feldolgozott fájlokhoz
            self.processed_files.add(filename)
            # Mentjük a feldolgozás idejét
            self.last_processed_time[filename] = current_time

        except FileNotFoundError:
            print("----")
            print(f"Fájl nem található vagy már áthelyezte: {filename}")
            print("----")

        print("---- Következő -----")
